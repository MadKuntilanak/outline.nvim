local Picker = require('outline.pickers')
local Preview = require('outline.preview')
local View = require('outline.view')
local cfg = require('outline.config')
local folding = require('outline.folding')
local hl_mod = require('outline.highlight')
local loading = require('outline.loading')
local parser = require('outline.parser')
local providers = require('outline.providers.init')
local symbols = require('outline.symbols')
local utils = require('outline.utils')

local api = vim.api
local uv = vim.uv or vim.loop
local strlen = vim.fn.strlen

local REFRESH_DEBOUNCE_MS = 120
local EMPTY_RETRY_MAX = 5
local EMPTY_RETRY_MS = 500

---@class outline.Sidebar
local Sidebar = {}

---@class outline.SidebarCodeState
---@field win integer
---@field buf integer

---@class outline.Sidebar
---@field id integer|string
---@field view outline.View
---@field items outline.Symbol[]
---@field flats outline.FlatSymbol[]
---@field lines string[]
---@field hovered outline.FlatSymbol[]
---@field original_cursor string
---@field code outline.SidebarCodeState
---@field augroup integer?
---@field max_line_size integer
---@field provider? outline.Provider
---@field provider_info? table
---@field preview outline.Preview|outline.LivePreview
---@field _ref_cache table?
---@field _symbols_cache table<integer, outline.Symbol[]>?

-- ┏╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┓
-- ╏                                   HELPERS                                   ╏
-- ┗╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┛

---Report a problem to the user. Safe to call from fast (libuv) contexts.
---@param msg string
---@param level? integer
local function notify(msg, level)
  vim.schedule(function()
    vim.notify('outline.nvim: ' .. msg, level or vim.log.levels.WARN)
  end)
end

---Wrap a callback so errors raised inside async contexts (provider replies,
---timers, autocmds) are reported with context instead of being swallowed.
---@param ctx string
---@param fn function
---@return function
local function guard(ctx, fn)
  return function(...)
    local ok, err = pcall(fn, ...)
    if not ok then
      notify(ctx .. ': ' .. tostring(err), vim.log.levels.ERROR)
    end
  end
end

-- NOTE: nvim_win_is_valid(0) is true (0 means "current window"), so the
-- 0-sentinel used for "no window" must be rejected explicitly.
local function win_ok(win)
  return type(win) == 'number' and win ~= 0 and api.nvim_win_is_valid(win)
end

local function buf_ok(buf)
  return type(buf) == 'number' and buf ~= 0 and api.nvim_buf_is_valid(buf)
end

---Any outline buffer (split OR float, of any sidebar).
local function is_outline_buf(buf)
  return buf_ok(buf) and vim.bo[buf].filetype == 'Outline'
end

local function is_float_win(win)
  return win_ok(win) and api.nvim_win_get_config(win).relative ~= ''
end

---Run fn with `win` as the current window (no-op switch if already there).
local function in_win(win, fn)
  if win_ok(win) and win ~= api.nvim_get_current_win() then
    return api.nvim_win_call(win, fn)
  end
  return fn()
end

---@param node outline.Symbol
---@param line integer 0-indexed
local function node_hit(node, line)
  if node.line == line then
    return true
  end
  local s, e = node.range_start, node.range_end
  return s ~= nil and e ~= nil and line >= s and line <= e
end

---Mark `hovered_ancestor` on the whole tree in ONE pass.
---@return boolean subtree_contains_hover
local function mark_hover(node, line)
  local child_hit = false
  for _, c in ipairs(node.children or {}) do
    if mark_hover(c, line) then
      child_hit = true
    end
  end
  node.hovered_ancestor = child_hit
  return child_hit or node_hit(node, line)
end

---Flatten a symbol tree (ignores reference nodes, looks through expanded refs).
local function flatten(nodes, out)
  out = out or {}
  for _, n in ipairs(nodes or {}) do
    if not n._is_ref then
      out[#out + 1] = n
      flatten(n._ref_shown and n._ref_orig_children or n.children, out)
    end
  end
  return out
end

---@param prefix_msg string
---@param filter_text any
local function filter_text_msg(prefix_msg, filter_text)
  if type(filter_text) ~= 'table' or #filter_text == 0 then
    return prefix_msg
  end
  if #filter_text == 1 then
    return prefix_msg .. ' ' .. filter_text[1]
  end
  local items = {}
  for _, v in ipairs(filter_text) do
    items[#items + 1] = '  ' .. v
  end
  return prefix_msg .. ':\n' .. table.concat(items, '\n')
end

---Place cursor on a symbol in the code window, reveal it, center, flash.
---@param win integer
---@param line integer 0-indexed
---@param character integer
---@param name string
local function jump_in_win(win, line, character, name)
  vim.fn.win_execute(win, "normal! m'")
  utils.set_cursor_safe(win, line, character)

  api.nvim_win_call(win, function()
    if vim.fn.foldclosed(line + 1) ~= -1 then
      vim.cmd('normal! zO')
    end
    if cfg.o.outline_window.center_on_jump then
      vim.cmd('normal! zz')
    end
  end)

  local text = api.nvim_buf_get_lines(api.nvim_win_get_buf(win), line, line + 1, false)[1]
  if not text then
    return
  end
  local col = math.min(character, #text)
  pcall(
    utils.flash_highlight,
    win,
    line + 1,
    cfg.o.outline_window.jump_highlight_duration,
    'OutlineJumpHighlight',
    { start_col = col, end_col = math.min(col + #name, #text) },
    'OutlineJumpHighlightNode'
  )
end

local function ref_path(node)
  local path = node._ref_file
  if not path then
    return nil
  end
  if path:match('^file://') then
    ---@diagnostic disable-next-line: deprecated
    local uri_to_fname = vim.uri and vim.uri.to_fname or vim.uri_to_fname
    path = uri_to_fname(path)
  end
  return vim.fn.fnamemodify(path, ':p')
end

-- ┏╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┓
-- ╏                                  LIFECYCLE                                  ╏
-- ┗╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┛

function Sidebar:new(id)
  return setmetatable({
    id = id,
    view = View:new(),
    preview = Preview:new(cfg.o.preview_window),
    code = { buf = 0, win = 0 },
    items = {},
    flats = {},
    hovered = {},
    original_cursor = vim.o.guicursor,
    max_line_size = 0,
    _retry_count = 0,
  }, { __index = Sidebar })
end

---Whether this sidebar still exists AND its view window is open.
---Use this at the top of every async entry point.
---@return boolean
function Sidebar:_alive()
  return (self.view ~= nil and self.view:is_open()) and true or false
end

function Sidebar:delete_autocmds()
  if self.augroup then
    pcall(api.nvim_del_augroup_by_id, self.augroup)
  end
  self.augroup = nil

  if self._cache_augroup then
    pcall(api.nvim_del_augroup_by_id, self._cache_augroup)
  end
  self._cache_augroup = nil
end

function Sidebar:_cancel_timer()
  local t = self._timer
  self._timer = nil
  if t and not t:is_closing() then
    t:stop()
    t:close()
  end
end

---Single, per-sidebar, trailing-edge debounce (latest call wins).
---@param ms integer
---@param fn function
function Sidebar:_debounce(ms, fn)
  self:_cancel_timer()
  local t = uv.new_timer()
  if not t then
    return
  end
  self._timer = t
  t:start(
    ms,
    0,
    vim.schedule_wrap(guard('refresh', function()
      if self._timer ~= t then
        return -- cancelled/replaced while the callback was queued
      end
      self._timer = nil
      if not t:is_closing() then
        t:stop()
        t:close()
      end
      if self:_alive() then
        fn()
      end
    end))
  )
end

function Sidebar:reset_state()
  self:_cancel_timer()
  if self._cursor_styled then
    vim.o.guicursor = self.original_cursor
    self._cursor_styled = false
  end
  self.code = { buf = 0, win = 0 }
  self.items = {}
  self.flats = {}
  self.hovered = {}
  self.provider = nil
  self.provider_info = nil
  self.max_line_size = 0
  self._symbols_cache = nil
  self._ref_cache = nil
  self._frozen = false
  self._freeze_snapshot = nil
  self._hover_line = nil
  self._hover_buf = nil
  self._retry_count = 0
  self:delete_autocmds()
  -- Window operations are not allowed inside buf_attach callbacks.
  vim.schedule(function()
    self:_freeze_indicator_close()
  end)
end

function Sidebar:destroy()
  self:_cancel_timer()
  self:_freeze_indicator_close()
  if self.preview then
    pcall(self.preview.close, self.preview)
  end
  self:reset_state()
  self.view = nil
  self.preview = nil
end

---Create the per-view autocmds/keymaps. Common tail of both setup flavours.
---@param is_float boolean
function Sidebar:_finish_setup(is_float)
  self._is_float = is_float

  -- clear state when the outline buffer goes away
  api.nvim_buf_attach(self.view.buf, false, {
    on_detach = function()
      self._is_float = false
      self:reset_state()
    end,
  })

  self:setup_keymaps()
  self:setup_buffer_autocmd()
  self:setup_attached_buffer_autocmd()
end

---Split flavour. Requires `self.code` to be captured already.
---@param opts table
function Sidebar:initial_setup(opts)
  self.view:setup_view(opts.split_command or cfg.get_split_command())
  self:_finish_setup(false)
end

---Float flavour. Requires `self.code` to be captured already.
---@param opts table
function Sidebar:initial_setup_float(opts)
  local float_opts =
    vim.tbl_deep_extend('force', cfg.o.outline_window.float or {}, opts.float_win_opts or {})
  self.view:setup_float_view(float_opts)
  self:_finish_setup(true)
end

---Decide which window/buffer this outline attaches to.
---
---When opened from inside ANOTHER outline (e.g. float opened while focus is in
---the split outline, or vice versa) the current window is an outline, not code.
---Attaching to it was why the second outline was empty: its "code buffer" was
---the other outline buffer, for which no provider exists.
---@param opts table
---@return boolean ok
---@return string? err
function Sidebar:_capture_code_context(opts)
  local win = api.nvim_get_current_win()
  local buf = api.nvim_win_get_buf(win)

  if is_outline_buf(buf) then
    local other = opts.code_win
    if not win_ok(other) or is_outline_buf(api.nvim_win_get_buf(other)) then
      return false, 'cannot open outline from an outline window (no code window known)'
    end
    -- Make the code window current so split/float is created relative to it.
    api.nvim_set_current_win(other)
    win, buf = other, api.nvim_win_get_buf(other)
  end

  self.code.win = win
  self.code.buf = buf
  return true
end

function Sidebar:_wipe_ghost_buffers(is_float)
  local name = (is_float and 'OUTLINE_FLOAT_' or 'OUTLINE_')
    .. tostring(api.nvim_get_current_tabpage())
  for _, b in ipairs(api.nvim_list_bufs()) do
    if vim.fn.fnamemodify(api.nvim_buf_get_name(b), ':t') == name then
      pcall(api.nvim_buf_delete, b, { force = true })
    end
  end
end

-- ┏╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┓
-- ╏                                   KEYMAPS                                   ╏
-- ┗╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┛

-- stylua: ignore start
---@param cfg_name string Field in cfg.o.keymaps
---@param method string|function If string, field in Sidebar
---@param args any[] Passed to method
function Sidebar:nmap(cfg_name, method, args)
  local keys = cfg.o.keymaps[cfg_name]
  if type(keys) ~= 'table' then
    return -- disabled (false/nil) by the user
  end

  local fn
  if type(method) == 'string' then
    fn = function() Sidebar[method](self, unpack(args)) end
  else
    fn = function() method(unpack(args)) end
  end

  for _, key in ipairs(keys) do
    local owner = self._keymap_owner[key]
    if owner and owner ~= cfg_name then
      vim.notify_once(
        ('outline.nvim: key %q is mapped to both "%s" and "%s"; "%s" wins'):format(key, owner, cfg_name, cfg_name),
        vim.log.levels.WARN
      )
    end
    self._keymap_owner[key] = cfg_name
    vim.keymap.set('n', key, fn, { silent = true, noremap = true, buffer = self.view.buf })
  end
end

function Sidebar:setup_keymaps()
  self._keymap_owner = {}
  local help = require('outline.help')

  -- Array (not hash) so the order, and therefore conflict resolution, is deterministic.
  local actions = {
    { 'show_help', help.show_keymap_help, {} },
    { 'close', function() self:close() end, {} },
    { 'goto_location', '_goto_location', { true } },
    { 'peek_location', '_goto_location', { false } },
    { 'restore_location', '_map_follow_cursor', {} },
    { 'goto_and_close', '_goto_and_close', {} },
    { 'down_and_jump', '_move_and_jump', { 'down' } },
    { 'up_and_jump', '_move_and_jump', { 'up' } },
    { 'fold_toggle', '_toggle_fold', {} },
    { 'fold', '_set_folded', { true } },
    { 'unfold', '_set_folded', { false } },
    { 'fold_toggle_all', '_toggle_all_fold', {} },
    { 'fold_all', '_set_all_folded', { true } },
    { 'unfold_all', '_set_all_folded', { false } },
    { 'fold_reset', '_set_all_folded', {} },
    { 'cycle_fold_depth', '_expand_autofold_depth', {} },
    { 'open_in_vsplit', '_open_with', { { mode = 'vsplit' } } },
    { 'open_in_split', '_open_with', { { mode = 'split' } } },
    { 'open_in_tab', '_open_with', { { mode = 'tabnew %' } } },
    { 'open_in_float', '_open_with', { { float = true } } },
    { 'filter_symbols', '_filter_kind_symbols', {} },
    { 'pick', '_select_and_goto_symbol', {} },
    { 'freeze', '_freeze', {} },
    { 'refresh', '_refresh', { true } },
    { 'unfreeze', '_thaw', {} },
    { 'toggle_freeze', '_toggle_freeze', {} },
    { 'save_to_qf', '_save_to_qf', {} },
    { 'next_ref_node', '_nav_ref_node', { true } },
    { 'prev_ref_node', '_nav_ref_node', { false } },
    { 'reference_symbol', providers.action, { self, 'show_references', { self } } },
    { 'rename_symbol', providers.action, { self, 'rename_symbol', { self } } },
    { 'code_actions', providers.action, { self, 'code_actions', { self } } },
    { 'hover_symbol', providers.action, { self, 'show_hover', { self } } },
  }

  for _, a in ipairs(actions) do
    ---@diagnostic disable-next-line param-type-mismatch
    self:nmap(a[1], a[2], a[3])
  end

  local pw = cfg.o.preview_window
  if pw.auto_preview and pw.live then
    self:nmap('toggle_preview', function() self.preview:focus() end, {})
  else
    self:nmap('toggle_preview', function() self.preview:toggle() end, {})
  end
end
-- stylua: ignore end

-- ┏╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┓
-- ╏                                  AUTOCMDS                                   ╏
-- ┗╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┛

---Autocmds for the outline buffer itself (+ global cache cleanup).
function Sidebar:setup_buffer_autocmd()
  local buf = self.view.buf
  local ow = cfg.o.outline_window

  api.nvim_create_autocmd('CursorMoved', {
    buffer = buf,
    callback = guard('outline cursor', function()
      if cfg.o.preview_window.auto_preview then
        self.preview:show()
      else
        self.preview:close()
      end
      -- Don't use _goto_location: we don't want auto-close here.
      if ow.auto_jump and self.provider then
        self:__goto_location(false)
      end
    end),
  })

  if ow.hide_cursor or type(ow.show_cursorline) == 'string' then
    -- guicursor is global: set when entering the outline, restore when leaving.
    self:update_cursor_style()
    api.nvim_create_autocmd('BufEnter', {
      buffer = buf,
      callback = guard('cursor style', function()
        self:update_cursor_style()
      end),
    })
    api.nvim_create_autocmd('BufLeave', {
      buffer = buf,
      callback = guard('cursor style', function()
        self:reset_cursor_style()
      end),
    })
  end

  -- Cache cleanup must not depend on the cursor options above.
  local group = api.nvim_create_augroup('outline_cache_' .. self.id, { clear = true })
  api.nvim_create_autocmd({ 'BufDelete', 'BufWipeout' }, {
    group = group,
    callback = function(ev)
      if self._symbols_cache then
        self._symbols_cache[ev.buf] = nil
      end
      if self._ref_cache then
        local prefix = tostring(ev.buf) .. ':'
        for k in pairs(self._ref_cache) do
          if k:sub(1, #prefix) == prefix then
            self._ref_cache[k] = nil
          end
        end
      end
    end,
  })
  self._cache_augroup = group
end

---Autocmds for the code buffer the outline is attached to.
---The group is ALWAYS recreated with clear=true so autocmds never stack.
function Sidebar:setup_attached_buffer_autocmd()
  local code_buf = self.code.buf
  if self._frozen or not buf_ok(code_buf) then
    return
  end

  local oi = cfg.o.outline_items
  local events = oi.auto_update_events
  local group = api.nvim_create_augroup('outline_' .. self.id, { clear = true })
  self.augroup = group

  if
    (oi.highlight_hovered_item or cfg.o.symbol_folding.auto_unfold_hover)
    and utils.str_or_nonempty_table(events.follow)
  then
    api.nvim_create_autocmd(events.follow, {
      group = group,
      buffer = code_buf,
      callback = guard('follow cursor', function()
        self:_highlight_current_item(self.code.win, oi.auto_set_cursor)
      end),
    })
  end

  -- Re-request symbols when the buffer changes (save, leave insert, ...).
  if utils.str_or_nonempty_table(events.items) then
    api.nvim_create_autocmd(events.items, {
      group = group,
      buffer = code_buf,
      callback = function()
        self:_refresh(false, true)
      end,
    })
  end
end

---Set hide_cursor depending on whether cursorline is 'focus_in_outline'
function Sidebar:update_cursor_style()
  local cl = cfg.o.outline_window.show_cursorline
  -- Still 'hide' cursor if show_cursorline is false (already warned in setup).
  local hide_cursor = type(cl) ~= 'string'

  if cl == 'focus_in_outline' or cl == 'focus_in_code' then
    utils.win_set_option(0, 'cursorline', cl == 'focus_in_outline')
    hide_cursor = cl == 'focus_in_outline'
  end

  if hide_cursor then
    local cur = vim.o.guicursor:match('n.-:([^,]+)')
    if cur then
      if not self._cursor_styled then
        self.original_cursor = vim.o.guicursor
      end
      vim.opt.guicursor:append('n:' .. cur .. '-Cursorline')
      self._cursor_styled = true
    end
  end
end

function Sidebar:reset_cursor_style()
  local cl = cfg.o.outline_window.show_cursorline
  if cl == 'focus_in_outline' or cl == 'focus_in_code' then
    utils.win_set_option(0, 'cursorline', cl ~= 'focus_in_outline')
  end
  if self._cursor_styled then
    vim.o.guicursor = self.original_cursor
    self._cursor_styled = false
  end
end

-- ┏╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┓
-- ╏                               RENDERING ENTRY                               ╏
-- ┗╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┛

---Set the outline cursor to current.line_in_outline and a convenient column.
---@param current? outline.FlatSymbol
function Sidebar:update_cursor_pos(current)
  if not current or not win_ok(self.code.win) or not win_ok(self.view.win) then
    return
  end

  local col = 0
  if cfg.o.outline_items.show_symbol_lineno then
    local buf = api.nvim_win_get_buf(self.code.win)
    -- Padding area between lineno column and start of guides
    col = #tostring(api.nvim_buf_line_count(buf) - 1)
  end
  pcall(api.nvim_win_set_cursor, self.view.win, { current.line_in_outline, col })
end

---Calls build_outline and then update_cursor_pos unless update_cursor == false
---@param update_cursor? boolean
---@param set_cursor_to_node? outline.Symbol|outline.FlatSymbol
function Sidebar:_update_lines(update_cursor, set_cursor_to_node)
  if not self:_alive() then
    return
  end
  local current = self:build_outline(set_cursor_to_node)
  if update_cursor ~= false then
    self:update_cursor_pos(current)
  end
end

-- ┏╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┓
-- ╏                          SYMBOL REQUESTS / REFRESH                          ╏
-- ┗╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┛

---The buffer the outline should describe right now: the focused buffer, or --
---while focus is inside an outline window -- the buffer shown in the code window.
---@return integer
function Sidebar:_target_buf()
  local cur = api.nvim_get_current_buf()
  if is_outline_buf(cur) then
    if win_ok(self.code.win) then
      return api.nvim_win_get_buf(self.code.win)
    end
    return self.code.buf
  end
  return cur
end

---Best window to use as context for `buf`.
---@return integer?
function Sidebar:_win_for_buf(buf)
  local cur = api.nvim_get_current_win()
  if api.nvim_win_get_buf(cur) == buf then
    return cur
  end
  if win_ok(self.code.win) and api.nvim_win_get_buf(self.code.win) == buf then
    return self.code.win
  end
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if api.nvim_win_get_buf(w) == buf and not is_outline_buf(buf) then
      return w
    end
  end
end

---Provider detection with `win` as context (providers look at the "current" buffer).
function Sidebar:_find_provider(win)
  local p, info
  in_win(win, function()
    p, info = providers.find_provider()
  end)
  return p, info
end

---Dispatch a symbol request with `win` as context, so that the request is
---always for the code buffer even when focus is in an outline window.
---(Assumes providers read the current buffer at dispatch time.)
---@param cb function
---@param opts? table
---@param win? integer
---@return boolean dispatched
function Sidebar:_request(cb, opts, win)
  local provider = self.provider
  if not provider then
    return false
  end
  local info = self.provider_info
  local wrapped = guard('symbol response', cb)
  in_win(win or self.code.win, function()
    provider.request_symbols(wrapped, opts, info)
  end)
  return true
end

---Point code.win/code.buf at `buf`. Re-attaches code-buffer autocmds on change.
---@return boolean changed
function Sidebar:_attach(buf)
  local changed = buf ~= self.code.buf
  local win = self:_win_for_buf(buf)
  if win then
    self.code.win = win
  end
  self.code.buf = buf
  if changed or not self.augroup then
    self:setup_attached_buffer_autocmd()
  end
  return changed
end

---@param buf? integer
---@return boolean new_buf
function Sidebar:refresh_setup(buf)
  self._retry_count = 0
  return self:_attach(buf or self:_target_buf())
end

---@param buf integer buffer the retry is for
---@param on_retry function
---@param on_give_up function
---@param silent? boolean keep the current display instead of "Waiting..."
function Sidebar:_handle_empty_response(buf, on_retry, on_give_up, silent)
  self._retry_count = (self._retry_count or 0) + 1

  if self._retry_count > EMPTY_RETRY_MAX then
    self._retry_count = 0
    on_give_up()
    return
  end

  if not silent then
    loading.set_loading(self.view.buf, true, true, 'Waiting for symbols ')
  end
  vim.defer_fn(
    guard('retry symbols', function()
      if self:_alive() and self:_target_buf() == buf then
        on_retry()
      end
    end),
    EMPTY_RETRY_MS
  )
end

---@param response any
---@return boolean ok
function Sidebar:_handle_invalid_response(response)
  if response == nil or type(response) ~= 'table' then
    utils.echo('No response from provider when requesting symbols!')
    return false
  end
  return true
end

function Sidebar:_show_no_symbols()
  loading.set_loading(
    self.view.buf,
    true,
    false,
    filter_text_msg('No symbols for', utils.render_filter_text(cfg))
  )
end

---Remember the symbols currently displayed, keyed by their buffer.
---Only called when switching away from a buffer (deepcopy is not free).
function Sidebar:_stash_items()
  local b = self.code.buf
  if buf_ok(b) and not vim.tbl_isempty(self.items or {}) then
    self._symbols_cache = self._symbols_cache or {}
    self._symbols_cache[b] = vim.deepcopy(self.items)
  end
end

---Cache a response that arrived after the user moved on.
function Sidebar:_cache_response(buf, response)
  if vim.tbl_isempty(response) then
    return
  end
  local items = parser.parse(response, buf)
  if not vim.tbl_isempty(items) then
    self._symbols_cache = self._symbols_cache or {}
    self._symbols_cache[buf] = items
  end
end

---Re-inject cached references (matching by buf:line + name).
---@param buf integer
function Sidebar:_restore_refs(buf)
  if not self._ref_cache then
    return
  end
  local function restore(nodes)
    for _, node in ipairs(nodes or {}) do
      local cached = self._ref_cache[tostring(buf) .. ':' .. tostring(node.line)]
      if cached and cached.node_name == node.name then
        node._ref_orig_children = cached.orig_children
        node._ref_shown = true
        node.children = cached.ref_children
        for _, child in ipairs(node.children) do
          child.parent = node
          child.parent_node = node
        end
        if folding.is_foldable(node) and folding.is_folded(node) then
          node.folded = false
        end
      end
      restore(node.children)
    end
  end
  restore(self.items)
end

---@param items outline.Symbol[]
function Sidebar:_merge_items(items)
  parser.merge_items_rec({ children = items }, { children = self.items })
end

---Empty provider reply: show cached symbols if any, keep retrying quietly.
function Sidebar:_on_empty_refresh(buf, newbuf)
  local cached = self._symbols_cache and self._symbols_cache[buf]
  self:_attach(buf)

  local function retry()
    if self.provider then
      self:_request(function(res)
        self:refresh_handler(res, buf)
      end, nil, self:_win_for_buf(buf))
    end
  end

  if cached then
    loading.set_loading(self.view.buf, false, false)
    self.items = cached
    self:_update_lines(newbuf or cfg.o.outline_items.auto_set_cursor)
    self:_handle_empty_response(buf, retry, function() end, true)
    return
  end

  self:_handle_empty_response(buf, retry, function()
    self:_show_no_symbols()
  end)
end

---@param response outline.ProviderSymbol[]
---@param request_buf? integer Buffer the request was dispatched for. Replies for
---  a buffer that is no longer the target are cached and otherwise dropped.
function Sidebar:refresh_handler(response, request_buf)
  if not self:_alive() then
    return
  end
  if not self:_handle_invalid_response(response) then
    return
  end

  local target = self:_target_buf()
  request_buf = request_buf or target
  if not buf_ok(request_buf) then
    return
  end

  -- Stale: user already moved to another buffer. Keep it for an instant return.
  if request_buf ~= target then
    self:_cache_response(request_buf, response)
    return
  end

  local newbuf = request_buf ~= self.code.buf
  if newbuf then
    self:_stash_items()
  end

  if vim.tbl_isempty(response) then
    self:_on_empty_refresh(request_buf, newbuf)
    return
  end

  local items = parser.parse(response, request_buf)
  if vim.tbl_isempty(items) then
    self:_attach(request_buf)
    self:_show_no_symbols()
    return
  end

  loading.set_loading(self.view.buf, false, false)
  self:refresh_setup(request_buf)
  self:_merge_items(items)
  self:_restore_refs(request_buf)
  self:_update_lines(newbuf or cfg.o.outline_items.auto_set_cursor)
end

function Sidebar:_has_expanded_refs()
  for _, node in ipairs(self.flats or {}) do
    if node._ref_shown then
      return true
    end
  end
  return false
end

---Request symbols for `buf`.
---@param buf integer
---@param force? boolean re-detect provider even if buffer did not change
function Sidebar:_request_for(buf, force)
  if not buf_ok(buf) then
    return
  end
  local switching = buf ~= self.code.buf
  local win = self:_win_for_buf(buf)

  if force or switching or not self.provider then
    self.provider, self.provider_info = self:_find_provider(win)
  end

  if not self.provider then
    if switching then
      self:refresh_setup(buf)
    end
    if switching or force then
      self:no_providers_ui()
    end
    return
  end

  self:_request(function(res)
    self:refresh_handler(res, buf)
  end, nil, win)
end

---Request if the target buffer changed, or (is_current) if the attached
---buffer's content changed.
---@param is_current boolean
function Sidebar:_sync(is_current)
  local target = self:_target_buf()
  if target == self.code.buf then
    if not is_current or self:_has_expanded_refs() then
      return -- expanded references would be thrown away by a refresh
    end
  end
  self:_request_for(target)
end

function Sidebar:_force_refresh()
  if self._frozen then
    self:_thaw(true)
  end
  self:__clean_ref()
  self:_request_for(self:_target_buf(), true)
  utils.echo('Outline refresh.')
end

---Re-request symbols from provider (no debouncing here; see `_refresh`).
---@param is_force boolean
---@param is_current boolean
function Sidebar:__refresh(is_force, is_current)
  if not self:_alive() then
    return
  end
  if is_force then
    self:_force_refresh()
    return
  end
  if self._frozen then
    return
  end
  -- Events inside any outline, or in transient floats (hover, completion...),
  -- must never retarget the outline.
  if is_outline_buf(api.nvim_get_current_buf()) or is_float_win(api.nvim_get_current_win()) then
    return
  end
  self:_sync(is_current)
end

---@param is_force? boolean
---@param is_current? boolean
function Sidebar:_refresh(is_force, is_current)
  if is_force then
    self:_cancel_timer()
    self:__refresh(true, false)
    return
  end
  is_current = is_current or false
  self:_debounce(REFRESH_DEBOUNCE_MS, function()
    self:__refresh(false, is_current)
  end)
end

function Sidebar:no_providers_ui()
  if not self:_alive() then
    return
  end
  self.view:rewrite_lines({ cfg.o.outline_window.no_provider_message })
  pcall(api.nvim_win_set_cursor, self.view.win, { 1, 0 })
end

-- ┏╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┓
-- ╏                          CODE WINDOW / NAVIGATION                           ╏
-- ┗╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┛

---Currently hovered node in outline
---@return outline.FlatSymbol|nil
function Sidebar:_current_node()
  if not self.view or not win_ok(self.view.win) then
    return
  end
  local line = api.nvim_win_get_cursor(self.view.win)[1]
  return self.flats and self.flats[line]
end

---Find (or recreate) a window for the attached code buffer.
---@param _? integer unused, kept for API compatibility
---@return integer? win
---@return string? err
function Sidebar:__resolve_handle_code_win(_)
  local snap = self._freeze_snapshot
  local buf, fname
  if self._frozen and snap then
    buf, fname = snap.buf, snap.filename
  else
    buf = self.code.buf
    fname = buf_ok(buf) and api.nvim_buf_get_name(buf) or ''
  end

  -- Buffer wiped: reload it from disk WITHOUT touching any window
  -- (`:edit` here could hit the outline window).
  if not buf_ok(buf) then
    if not fname or fname == '' then
      return nil, 'code buffer is gone'
    end
    buf = vim.fn.bufadd(fname)
    vim.fn.bufload(buf)
    if snap and self._frozen then
      snap.buf = buf
    else
      self.code.buf = buf
    end
  end

  local wins = api.nvim_tabpage_list_wins(0)

  for _, w in ipairs(wins) do
    if w ~= self.view.win and api.nvim_win_get_buf(w) == buf then
      self.code.win = w
      return w
    end
  end

  local base
  for _, w in ipairs(wins) do
    if
      w ~= self.view.win
      and not is_float_win(w)
      and not is_outline_buf(api.nvim_win_get_buf(w))
    then
      base = w
      break
    end
  end
  if not base then
    return nil, 'no window available to restore the code view'
  end

  local ok, win = pcall(api.nvim_open_win, buf, false, { win = base, split = 'right' })
  if not ok then
    return nil, tostring(win)
  end
  self.code.win = win
  utils.echo('Previous code window was closed. Restoring code view.')
  return win
end

---@return boolean ok
function Sidebar:_ensure_code_win()
  if win_ok(self.code.win) then
    return true
  end
  local win, err = self:__resolve_handle_code_win()
  if not win then
    notify(err or 'code window is unavailable')
    return false
  end
  return true
end

function Sidebar:_show_node_buf(node)
  local snap = self._frozen and self._freeze_snapshot
  local buf = snap and snap.buf or self.code.buf

  local path = ref_path(node)
  if path then
    if vim.fn.bufloaded(path) == 0 and vim.fn.filereadable(path) == 0 then
      return false, 'file is not readable: ' .. path
    end
    buf = vim.fn.bufadd(path)
    vim.bo[buf].buflisted = true
  end

  if not buf_ok(buf) then
    return false, 'invalid buffer'
  end

  local win = self.code.win
  if api.nvim_win_get_buf(win) == buf then
    return true
  end

  vim.fn.win_execute(win, "normal! m'")
  if buf ~= self.code.buf and not self._frozen then
    self:_freeze()
  end
  return pcall(api.nvim_win_set_buf, win, buf)
end

---@param change_focus boolean
function Sidebar:__goto_location(change_focus)
  if not self.provider then
    return
  end
  local node = self:_current_node()
  if not node or not self:_ensure_code_win() then
    return
  end

  local ok, err = self:_show_node_buf(node)
  if not ok then
    notify('cannot open reference: ' .. tostring(err))
    return
  end

  jump_in_win(self.code.win, node.line, node.character, node.name)

  if change_focus then
    vim.fn.win_gotoid(self.code.win)
  end
end

---Wraps __goto_location and handles auto_close.
---@param change_focus boolean
function Sidebar:_goto_location(change_focus)
  self:__goto_location(change_focus)
  if change_focus and cfg.o.outline_window.auto_close then
    self:close()
  end
end

function Sidebar:_goto_and_close()
  self:__goto_location(true)
  self:close()
end

---Jump to location and close float (default <CR> in float mode).
function Sidebar:_goto_and_close_float()
  self:__goto_location(true)
  if self._is_float then
    self:close()
  end
end

---Goto location in code, run fn(), then go back to the outline (focus is
---restored even if fn fails; the error is re-raised afterwards).
---@param fn function
function Sidebar:wrap_goto_location(fn)
  local pos = api.nvim_win_get_cursor(0)
  self:__goto_location(true)
  local ok, err = pcall(fn)
  if win_ok(self.view.win) then
    vim.fn.win_gotoid(self.view.win)
    pcall(api.nvim_win_set_cursor, self.view.win, pos)
  end
  if not ok then
    error(err, 0)
  end
end

---@param direction "up"|"down"
function Sidebar:_move_and_jump(direction)
  local cur = api.nvim_win_get_cursor(0)
  cur[1] = cur[1] + (direction == 'down' and 1 or -1)
  pcall(api.nvim_win_set_cursor, 0, cur)
  self:__goto_location(false)
end

-- ┏╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┓
-- ╏                                   FOLDING                                   ╏
-- ┗╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┛

---Cycle `autofold_depth` 1..5 and re-apply it (clears explicit fold overrides).
function Sidebar:_expand_autofold_depth()
  local sf = cfg.o.symbol_folding
  local max_fold = 5
  local depth = sf.autofold_depth or 0 -- may be false/nil
  depth = (depth >= max_fold) and 1 or depth + 1
  sf.autofold_depth = depth -- must be set BEFORE resetting, or the old depth is applied
  utils.echo('Using `fold depth`:' .. tostring(depth))
  self:_set_all_folded(nil)
end

---@param move_cursor boolean?
function Sidebar:_toggle_fold(move_cursor)
  if not self.provider then
    return
  end
  local node = self:_current_node()
  if not node or not self:_ensure_code_win() then
    return
  end

  local is_folded = folding.is_folded(node)
  if folding.is_foldable(node) then
    self:_set_folded(not is_folded, move_cursor)
  else
    self:_set_folded(is_folded, move_cursor)
  end
end

---@param folded boolean
---@param move_cursor? boolean
---@param node_index? integer
function Sidebar:_set_folded(folded, move_cursor, node_index)
  if not self.provider then
    return
  end
  local node = (node_index and self.flats[node_index]) or self:_current_node()
  if not node then
    return
  end

  if folding.is_foldable(node) and folded ~= folding.is_folded(node) then
    node.folded = folded
    if move_cursor and win_ok(self.view.win) then
      pcall(api.nvim_win_set_cursor, self.view.win, { node.line_in_outline, 0 })
    end
    self:_update_lines(false)
  elseif node.parent then
    -- Leaf (or nothing to change): apply to the parent instead.
    local parent = self.flats[node.parent.line_in_outline]
    if parent then
      self:_set_folded(folded, not parent.folded and folded, parent.line_in_outline)
    end
  end
end

---@param nodes? outline.Symbol[]
function Sidebar:_toggle_all_fold(nodes)
  if not self.provider then
    return
  end
  local any_open = false
  for _, n in ipairs(self.flats or {}) do
    if folding.is_foldable(n) and not folding.is_folded(n) then
      any_open = true
      break
    end
  end
  -- something open -> fold everything, otherwise unfold everything
  self:_set_all_folded(any_open, nodes)
end

---@param folded? boolean nil = drop explicit state, fall back to autofold_depth
---@param nodes? outline.Symbol[]
function Sidebar:_set_all_folded(folded, nodes)
  if not self.provider then
    return
  end
  local current = self:_current_node()
  if not current then
    return
  end

  local function apply(list)
    for _, n in ipairs(list or {}) do
      n.folded = folded
      apply(n.children)
    end
  end
  apply(nodes or self.items)

  self:_update_lines(true, current)
end

-- ┏╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┓
-- ╏                               WINDOW ACTIONS                                ╏
-- ┗╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┛

function Sidebar:has_code_win()
  return win_ok(self.code.win) and buf_ok(self.code.buf)
end

---@see outline.follow_cursor
---@param opts? outline.OutlineOpts
---@return boolean ok
function Sidebar:follow_cursor(opts)
  if not self:_alive() or not self:has_code_win() then
    return false
  end
  self:_highlight_current_item(self.code.win, true, true)

  if not opts or opts.focus_outline then
    self:focus()
  end
  return true
end

function Sidebar:_map_follow_cursor()
  if not self:follow_cursor({ focus_outline = true }) then
    utils.echo('Code window no longer active. Try closing and reopening the outline.')
  end
end

---@param opts? outline.OutlineOpts
---@return boolean is_open
function Sidebar:toggle(opts)
  if self:_alive() then
    self:close()
    return false
  end
  self:open(opts)
  return true
end

---@see outline.open_outline
---@param opts? outline.OutlineOpts  `code_win` may carry the code window when
---  opening from inside another outline (see `_capture_code_context`).
function Sidebar:open(opts)
  opts = opts or { focus_outline = true }

  if self:_alive() then
    if self._frozen then
      self:_thaw()
    end
    if opts.float_win or (cfg.o.outline_window.focus_on_open and opts.focus_outline) then
      self:focus()
    end
    return
  end

  local ok, err = self:_capture_code_context(opts)
  if not ok and err then
    notify(err)
    return
  end

  self:__clean_ref(true)
  self:_clear_freeze()
  self:_wipe_ghost_buffers(opts.float_win)

  self.preview.s = self
  self.provider, self.provider_info = self:_find_provider(self.code.win)

  local setup_ok, setup_err = pcall(function()
    if opts.float_win then
      self:initial_setup_float(opts)
    else
      self:initial_setup(opts)
    end
  end)
  if not setup_ok then
    pcall(self.view.close, self.view)
    self:reset_state()
    notify('failed to open outline: ' .. tostring(setup_err), vim.log.levels.ERROR)
    return
  end

  loading.set_loading(self.view.buf, true, true, 'Waiting for symbols ')

  if self.provider then
    self:_request(function(response)
      self:initial_populate(response, opts)
    end, opts, self.code.win)
  else
    loading.set_loading(self.view.buf, false, false)
    self:no_providers_ui()
  end

  if opts.float_win then
    self:focus()
  elseif not cfg.o.outline_window.focus_on_open or not opts.focus_outline then
    vim.fn.win_gotoid(self.code.win)
  end
end

---@param response outline.ProviderSymbol[]
---@param opts? table
function Sidebar:initial_populate(response, opts)
  if not self:_alive() then
    return
  end
  loading.set_loading(self.view.buf, false, false)
  if not self:_handle_invalid_response(response) then
    return
  end
  opts = opts or {}
  local buf = self.code.buf

  if vim.tbl_isempty(response) then
    self:_handle_empty_response(buf, function()
      if self.provider then
        self:_request(function(res)
          self:initial_populate(res, opts)
        end, opts, self.code.win)
      end
    end, function()
      loading.set_loading(self.view.buf, true, false, 'No symbols found')
    end)
    return
  end

  self._retry_count = 0
  local items = parser.parse(response, buf)
  if vim.tbl_isempty(items) then
    self:_show_no_symbols()
    return
  end
  self.items = items
  self:_update_lines(true)
end

---@param opts outline.OutlineOpenWith
function Sidebar:_open_with(opts)
  if not opts or not self.provider or not self:_current_node() then
    return
  end
  if not self:_ensure_code_win() then
    return
  end

  if opts.float then
    self.preview.s = self.preview.s or self
    self.preview:toggle()
    self.preview:focus()
    return
  end

  api.nvim_set_current_win(self.code.win)
  vim.cmd(opts.mode)
  vim.cmd('wincmd =')
  self.code.win = api.nvim_get_current_win()

  self:__goto_location(true)
end

function Sidebar:_filter_kind_symbols()
  local kind_symbols = utils.get_contents_symbols(cfg)
  if not kind_symbols or #kind_symbols == 0 then
    return
  end

  if #kind_symbols == 0 then
    utils.echo('No symbols to filter.')
    return
  end

  Picker.filter_symbols(
    cfg,
    kind_symbols,
    guard('filter symbols', function(sel_symbols)
      if #sel_symbols == 0 then
        sel_symbols = nil
      end

      cfg.o.symbols.filter = sel_symbols
      -- cfg.o.outline_window.width = 25 -- hard code is bad!
      cfg.o.outline_window.width = cfg.get_window_width()
      cfg.setup(vim.tbl_deep_extend('force', {}, cfg.defaults, cfg.o or {}))

      if self.view:is_open() and self:has_code_win() then
        self:refresh_setup()
      end

      -- wait some time to avoid buffer-name conflict
      vim.wait(1500, function()
        return self.view:is_open()
      end)

      notify(
        'filter has been set to `'
          .. (not sel_symbols and 'default symbols' or table.concat(sel_symbols, ', '))
          .. '`'
      )
    end)
  )
end

---Pick any symbol (even inside folded nodes) and jump to it.
---Works on the tree directly, so no fold state is touched, no re-render, and
---nothing to restore when the picker is cancelled.
---@param nodes? outline.Symbol[]
function Sidebar:_select_and_goto_symbol(nodes)
  local labels, lookup = {}, {}

  for _, e in ipairs(flatten(nodes or self.items)) do
    local label = string.format('%-10s - %s %s', symbols.kinds[e.kind] or '', e.icon or '', e.name)
    if lookup[label] then -- same kind+icon+name: make it unique, otherwise the jump goes to the wrong one
      label = ('%s (%d:%d)'):format(label, e.line + 1, e.character + 1)
    end
    lookup[label] = e
    labels[#labels + 1] = label
  end

  if #labels == 0 then
    utils.echo('No symbols to pick.')
    return
  end

  Picker.pick_symbol(
    cfg,
    labels,
    guard('pick symbol', function(sel)
      local node = sel and lookup[sel]
      if not node or not self:_ensure_code_win() then
        return
      end
      local ok, err = self:_show_node_buf(node)
      if not ok then
        notify(tostring(err))
        return
      end
      jump_in_win(self.code.win, node.line, node.character, node.name)
      vim.fn.win_gotoid(self.code.win)
    end)
  )
end

---@see outline.close_outline
function Sidebar:close()
  local code_win = self.code.win
  self:_cancel_timer()
  self:_clear_freeze()
  self:__clean_ref(true)
  self.view:close()
  self.preview:close()
  if win_ok(code_win) then
    vim.fn.win_gotoid(code_win)
  end
end

---@see outline.focus_outline
---@return boolean is_open
function Sidebar:focus()
  if self:_alive() then
    vim.fn.win_gotoid(self.view.win)
    return true
  end
  return false
end

---Restore the buffer + cursor saved at freeze time.
function Sidebar:_restore_snapshot(snap)
  local buf = snap.buf
  if not buf_ok(buf) then
    if not snap.filename or snap.filename == '' then
      return
    end
    buf = vim.fn.bufadd(snap.filename)
    vim.fn.bufload(buf)
  end
  if not self:_ensure_code_win() then
    return
  end

  local win = self.code.win
  api.nvim_win_set_buf(win, buf)
  local row = math.min(snap.cursor[1], api.nvim_buf_line_count(buf))
  api.nvim_win_set_cursor(win, { row, snap.cursor[2] })
  if cfg.o.outline_window.center_on_jump then
    vim.fn.win_execute(win, 'normal! zz')
  end
end

---@see outline.focus_code
---@return boolean ok
function Sidebar:focus_code()
  -- Frozen: go back to exactly where it was frozen, wherever the user wandered
  -- since (more reliable than <C-o>, which depends on the jumplist).
  local snap = self._frozen and self._freeze_snapshot
  if snap then
    self:_thaw(true)
    local ok, err = pcall(self._restore_snapshot, self, snap)
    if not ok then
      notify('cannot focus code: ' .. tostring(err))
    end
  end

  if not self:_ensure_code_win() then
    return false
  end
  vim.fn.win_gotoid(self.code.win)
  return true
end

---@see outline.focus_toggle
---@return boolean ok
function Sidebar:focus_toggle()
  if not (self:_alive() and self:has_code_win()) then
    return false
  end
  if vim.fn.win_getid() == self.code.win then
    vim.fn.win_gotoid(self.view.win)
  else
    vim.fn.win_gotoid(self.code.win)
  end
  return true
end

---@return boolean is_open
function Sidebar:is_open()
  return self:_alive()
end

function Sidebar:has_focus()
  return self:_alive() and vim.fn.win_getid() == self.view.win
end

---@param node? outline.FlatSymbol
function Sidebar:_auto_open_line_folded(node)
  node = node or self:_current_node()
  if not node then
    return
  end
  vim.schedule(function()
    if win_ok(self.code.win) then
      api.nvim_win_call(self.code.win, function()
        if vim.fn.foldclosed(node.line + 1) ~= -1 then
          vim.cmd('silent! foldopen!')
        end
      end)
    end
  end)
end

---Whether there is currently an available provider.
---@return boolean has_provider
function Sidebar:has_provider()
  if self:has_focus() then
    return self.provider ~= nil
  end
  return providers.has_provider()
end

function Sidebar:update_width()
  local aw = cfg.o.outline_window.auto_width
  if not aw.enabled or not self:_alive() then
    return
  end

  local padding = 2
  local min_width = cfg.o.outline_window.width
  local max_width = aw.max_width
  if cfg.o.outline_window.relative_width then
    max_width = math.floor(vim.o.columns * (max_width / 100))
  end

  local new_width = math.min(max_width, math.max(min_width, self.max_line_size + padding))

  -- Only resize on significant change (avoid constant tiny adjustments)
  if math.abs(new_width - api.nvim_win_get_width(self.view.win)) > 1 then
    if vim.fn.has('nvim-0.13') == 1 then
      vim.api.nvim_win_resize(self.view.win, new_width, -1, { anchor = 'left' })
    else
      ---@diagnostic disable-next-line: deprecated
      api.nvim_win_set_width(self.view.win, new_width)
    end
  end
end

---@param winnr? integer
---@param update_cursor? boolean
---@param force? boolean re-render even if the cursor line did not change
function Sidebar:_highlight_current_item(winnr, update_cursor, force)
  -- self.provider is cached; providers.has_provider() would re-scan on EVERY
  -- CursorMoved.
  if not self.provider or not self:_alive() then
    return
  end
  if not win_ok(self.code.win) or winnr ~= self.code.win then
    -- Only ever follow the known code window (avoid side effects elsewhere).
    return
  end

  if not force and winnr then
    -- Horizontal moves and re-entering the same line cannot change the result;
    -- skip the (full) re-render.
    local line = api.nvim_win_get_cursor(winnr)[1]
    if line == self._hover_line and api.nvim_win_get_buf(winnr) == self._hover_buf then
      return
    end
  end

  self:_update_lines(update_cursor)
end

---Cursor row (0-indexed) used for hover; falls back to the frozen position when
---the code window currently shows a different buffer (e.g. a reference file).
local function hovered_line_of(self)
  if api.nvim_win_get_buf(self.code.win) == self.code.buf then
    return api.nvim_win_get_cursor(self.code.win)[1] - 1
  end
  local snap = self._freeze_snapshot
  return snap and (snap.cursor[1] - 1) or -1
end

---Clears virtual text, parses each node and rewrites the outline buffer
---(lines, highlights, virtual text).
---@note New items must already be in `self.items`. `self.flats` is overwritten.
---@param find_node? outline.FlatSymbol|outline.Symbol Set cursor to this node instead of the hovered one
---@return outline.FlatSymbol|nil set_cursor_to_this_node
function Sidebar:build_outline(find_node)
  if not win_ok(self.code.win) or not buf_ok(self.code.buf) then
    return
  end

  local hovered_line = hovered_line_of(self)
  self._hover_line = hovered_line + 1
  self._hover_buf = api.nvim_win_get_buf(self.code.win)

  mark_hover({ children = self.items }, hovered_line)
  self.hovered = {}

  ---@type outline.FlatSymbol Deepest visible matching node to set cursor
  local put_cursor
  self.flats = {}
  local line_count = 0
  local lines = {} ---@type string[]
  local details = {} ---@type string[]
  local linenos = {} ---@type string[]
  local hl = {} ---@type outline.HL[]

  -- Reset every update as the largest line may have shrunk
  self.max_line_size = 0

  -- Lineno column width = digits of (max_line - 1) so a power-of-ten line count
  -- does not shift the whole column; plus 1 space of padding.
  local lineno_offset = 0
  local lineno_prefix = ''
  local lineno_max_width = #tostring(api.nvim_buf_line_count(self.code.buf) - 1)
  if cfg.o.outline_items.show_symbol_lineno then
    lineno_offset = math.max(2, lineno_max_width) + 1
    lineno_prefix = string.rep(' ', lineno_offset)
  end

  local function save_hl(name, from, to)
    hl[#hl + 1] = { line = line_count, name = name, from = from, to = to }
  end

  local guide_markers = cfg.o.guides.markers or {}
  local fold_markers = cfg.o.symbol_folding.markers
  local auto_width = cfg.o.outline_window.auto_width

  for node in parser.preorder_iter(self.items) do
    line_count = line_count + 1
    node.line_in_outline = line_count
    self.flats[line_count] = node

    node.hovered = node_hit(node, hovered_line)
    if node.hovered then
      -- Not set for children, but that's fine: unfold re-runs this function.
      self.hovered[#self.hovered + 1] = node
      if not find_node then
        put_cursor = node
      end
    elseif node.hovered_ancestor then
      self.hovered[#self.hovered + 1] = node
    end

    if find_node and find_node == node then
      put_cursor = node
    end

    details[#details + 1] = node.detail or ''
    local lineno = tostring((node.range_start or node.line) + 1)
    linenos[#linenos + 1] = string.rep(' ', lineno_max_width - #lineno) .. lineno

    -- Guides for the line prefix
    local pref = utils.str_to_table(string.rep(' ', node.depth))
    local fold_marker_width = 0

    if folding.is_foldable(node) then
      local marker = folding.is_folded(node) and fold_markers[1] or fold_markers[2]
      pref[#pref] = marker
      fold_marker_width = strlen(marker)
    elseif node.depth > 1 then
      -- Rightmost guide for the direct parent; only when there is no fold marker
      pref[#pref] = node.isLast and guide_markers.bottom or guide_markers.middle
    end

    -- Vertical guides for every ancestor that is not the last sibling, from the
    -- first grandparent up to the second-last ancestor (the last ancestor is the
    -- outline root and has no guide).
    local iternode = node
    for i = node.depth - 1, 2, -1 do
      iternode = iternode.parent_node
      if not iternode.isLast then
        pref[i] = guide_markers.vertical
      end
    end

    local pref_str = table.concat(pref, ' ')
    local total_pref_len = lineno_offset + #pref_str

    -- Guide hl: start of prefix until the fold marker. Fold hl: marker until icon.
    save_hl('OutlineGuides', lineno_offset, total_pref_len - fold_marker_width)
    if fold_marker_width > 0 then
      save_hl('OutlineFoldMarker', total_pref_len - fold_marker_width, total_pref_len + 1)
    end

    local line = lineno_prefix .. pref_str
    local icon_pref = 0
    local node_icon = node.icon or ''
    if node_icon ~= '' then
      line = line .. ' ' .. node_icon
      icon_pref = 1
    end
    line = line .. ' ' .. node.name

    local hl_start = #pref_str + #lineno_prefix + icon_pref
    local hl_end = hl_start + #node_icon -- until after icon
    local kind_entry = symbols.kinds[node.kind]
    local icon_entry = kind_entry and cfg.o.symbols.icons[kind_entry]
    -- Reference nodes: icon_hl from config, else inherit the symbol kind color
    local hl_type
    if node._is_ref and cfg.o.references and cfg.o.references.icon_hl then
      hl_type = cfg.o.references.icon_hl
    else
      hl_type = icon_entry and icon_entry.hl or 'Normal'
    end
    save_hl(hl_type, hl_start, hl_end)

    -- Used for hover highlights
    node.prefix_length = hl_end + 1

    -- Lines passed to nvim_buf_set_lines cannot contain newlines
    line = line:gsub('\n', ' ')
    lines[#lines + 1] = line

    if auto_width.enabled then
      local width = vim.fn.strwidth(line)
      if auto_width.include_symbol_details and node.detail then
        width = width + vim.fn.strwidth(node.detail)
      end
      self.max_line_size = math.max(self.max_line_size, width)
    end
  end

  self:update_width()

  self.view:clear_all_ns()
  self.view:rewrite_lines(lines)
  self.view:add_hl_and_ns(hl, self.flats, details, linenos)
  self.lines = lines

  -- Marker on nodes with references expanded
  if buf_ok(self.view.buf) then
    local refs = cfg.o.references or {}
    local ref_marker = refs.marker or ' 󰆽'
    local ref_marker_hl = refs.marker_hl or 'DiagnosticHint'
    for _, node in ipairs(self.flats) do
      if node._ref_shown then
        api.nvim_buf_set_extmark(self.view.buf, hl_mod.ns.vt, node.line_in_outline - 1, 0, {
          virt_text = { { ref_marker, ref_marker_hl } },
          virt_text_pos = 'eol',
          hl_mode = 'combine',
        })
      end
    end
  end

  return put_cursor
end

-- ┏╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┓
-- ╏                                   FREEZE                                    ╏
-- ┗╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┛

local function indicator_pos(parent_win, anchor, row_offset)
  local east = anchor == 'SE' or anchor == 'NE'
  local south = anchor == 'SE' or anchor == 'SW'
  local col = east and api.nvim_win_get_width(parent_win) or 0
  local row = south and (api.nvim_win_get_height(parent_win) - row_offset) or row_offset
  return row, col
end

local function hl_attr(spec, fallback_attr)
  spec = spec or {}
  local hl = api.nvim_get_hl(0, { name = spec.group or 'WarningMsg', link = false })
  return hl[spec.attr or fallback_attr]
end

---Small floating badge in a corner of the outline window while frozen.
function Sidebar:_freeze_indicator_open()
  self:_freeze_indicator_close()
  if not self:_alive() then
    return
  end

  local fi = cfg.o.frozen_indicator or {}

  local name = buf_ok(self.code.buf)
      and vim.fn.fnamemodify(api.nvim_buf_get_name(self.code.buf), ':t')
    or ''
  if name == '' then
    name = tostring(self.code.buf)
  end
  local icon = (fi.icon or ' ') .. name

  -- Default corner: opposite side of the outline, so it never covers tree text
  local default_anchor = (cfg.o.outline_window.position == 'left') and 'SE' or 'SW'
  local anchor = fi.anchor or default_anchor

  local sep = fi.sep or {}
  local sepBack, sepFront = sep.back or '', sep.front or ''
  -- Solid block on the side touching the window edge
  if anchor == 'SW' or anchor == 'NW' then
    sepBack = '█'
  else
    sepFront = '█'
  end
  local text = sepBack .. icon .. sepFront

  local row_offset = fi.row_offset or 0
  local row, col = indicator_pos(self.view.win, anchor, row_offset)

  local bg = hl_attr(fi.hl_bg, 'bg')
  local fg = hl_attr(fi.hl_fg, 'bg')
  api.nvim_set_hl(0, 'OutlineFrozen', { fg = fg, bg = bg, bold = true })
  api.nvim_set_hl(0, 'OutlineFrozenSep', { fg = bg })

  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, { text })

  local ns = api.nvim_create_namespace('freeze_indicator')
  local col_byte = 0
  for _, seg in ipairs({
    { sepBack, 'OutlineFrozenSep' },
    { icon, 'OutlineFrozen' },
    { sepFront, 'OutlineFrozenSep' },
  }) do
    api.nvim_buf_set_extmark(buf, ns, 0, col_byte, {
      end_row = 0,
      end_col = col_byte + #seg[1],
      hl_group = seg[2],
    })
    col_byte = col_byte + #seg[1]
  end

  api.nvim_set_option_value('modifiable', false, { buf = buf })
  api.nvim_set_option_value('bufhidden', 'wipe', { buf = buf })

  local win = api.nvim_open_win(buf, false, {
    relative = 'win',
    win = self.view.win,
    anchor = anchor,
    row = row,
    col = col,
    width = vim.fn.strdisplaywidth(text),
    height = 1,
    style = 'minimal',
    focusable = false,
    zindex = 50,
  })

  local winhl = (fi.winhl and #fi.winhl > 0) and fi.winhl or 'Normal:Normal,FloatBorder:Normal'
  api.nvim_set_option_value('winhighlight', winhl, { win = win, scope = 'local' })

  self._freeze_indicator_win = win
  self._freeze_indicator_buf = buf

  local group = api.nvim_create_augroup('outline_freeze_' .. self.id, { clear = true })
  api.nvim_create_autocmd({ 'WinResized', 'VimResized' }, {
    group = group,
    callback = guard('freeze indicator', function()
      if not (self.view and win_ok(self.view.win)) then
        self:_freeze_indicator_close()
        return
      end
      if win_ok(win) then
        local r, c = indicator_pos(self.view.win, anchor, row_offset)
        api.nvim_win_set_config(win, {
          relative = 'win',
          win = self.view.win,
          anchor = anchor,
          row = r,
          col = c,
        })
      end
    end),
  })
  self._freeze_group = group
end

function Sidebar:_freeze_indicator_close()
  if win_ok(self._freeze_indicator_win) then
    pcall(api.nvim_win_close, self._freeze_indicator_win, true)
  end
  if self._freeze_group then
    pcall(api.nvim_del_augroup_by_id, self._freeze_group)
  end
  self._freeze_group = nil
  self._freeze_indicator_win = nil
  self._freeze_indicator_buf = nil
end

---Forget freeze state without any side effects on buffers/windows.
function Sidebar:_clear_freeze()
  self._frozen = false
  self._freeze_snapshot = nil
  self:_freeze_indicator_close()
end

---Freeze the outline: stop following/watching buffer changes.
function Sidebar:_freeze()
  if not buf_ok(self.code.buf) then
    return
  end
  self._frozen = true
  -- Exact buffer + cursor at freeze time; focus_code() restores from here.
  -- Filename is a fallback if the buffer is wiped afterwards.
  self._freeze_snapshot = {
    buf = self.code.buf,
    filename = api.nvim_buf_get_name(self.code.buf),
    cursor = win_ok(self.code.win) and api.nvim_win_get_cursor(self.code.win) or { 1, 0 },
  }

  -- Stop follow/refresh autocmds and any pending refresh
  if self.augroup then
    pcall(api.nvim_del_augroup_by_id, self.augroup)
    self.augroup = nil
  end
  self:_cancel_timer()

  local name = vim.fn.fnamemodify(self._freeze_snapshot.filename, ':t')
  utils.echo('Outline frozen on: ' .. (name ~= '' and name or tostring(self.code.buf)))
  self:_freeze_indicator_open()
end

---Thaw a frozen outline: resume normal follow/watch behaviour.
---@param no_refresh? boolean skip syncing to the buffer the user is in now
function Sidebar:_thaw(no_refresh)
  if not self._frozen then
    return
  end
  self:_clear_freeze()
  self:setup_attached_buffer_autocmd()

  if not no_refresh and self:_ensure_code_win() then
    -- Pick up wherever the user is now (works from inside the outline too)
    self:_sync(false)
  end
  utils.echo('Outline unfrozen.')
end

---@return boolean frozen Whether the outline is now frozen.
function Sidebar:_toggle_freeze()
  if self._frozen then
    self:_thaw()
    return false
  end
  self:_freeze()
  return true
end

-- ┏╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┓
-- ╏                                 REFERENCES                                  ╏
-- ┗╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┛

---Collapse all expanded references (and their cache) of the attached buffer.
---@param no_render? boolean don't redraw (e.g. right before closing)
function Sidebar:__clean_ref(no_render)
  if self._ref_cache then
    local prefix = tostring(self.code.buf) .. ':'
    for k in pairs(self._ref_cache) do
      if k:sub(1, #prefix) == prefix then
        self._ref_cache[k] = nil
      end
    end
  end

  local function clean(nodes)
    for _, node in ipairs(nodes or {}) do
      if node._ref_shown then
        node._ref_shown = nil
        node.children = node._ref_orig_children or {}
        node._ref_orig_children = nil
      else
        clean(node.children)
      end
    end
  end
  clean(self.items)

  -- Needed when called before the window is open (e.g. re-open)
  if self.view and buf_ok(self.view.buf) then
    api.nvim_buf_clear_namespace(self.view.buf, hl_mod.ns.vt, 0, -1)
  end

  if not no_render and self:_alive() then
    self:_update_lines(false)
  end
end

---Jump to the next/previous node that has references expanded.
---@param next boolean true = next, false = previous
function Sidebar:_nav_ref_node(next)
  if not self:_alive() then
    return
  end

  local ref_lines = {}
  for _, node in ipairs(self.flats or {}) do
    if node._is_ref and node.line_in_outline then
      ref_lines[#ref_lines + 1] = node.line_in_outline
    end
  end
  if #ref_lines == 0 then
    utils.echo('No expanded references in outline.')
    return
  end

  local cur = api.nvim_win_get_cursor(self.view.win)[1]
  local target
  if next then
    for _, ln in ipairs(ref_lines) do
      if ln > cur then
        target = ln
        break
      end
    end
    target = target or ref_lines[1]
  else
    for i = #ref_lines, 1, -1 do
      if ref_lines[i] < cur then
        target = ref_lines[i]
        break
      end
    end
    target = target or ref_lines[#ref_lines]
  end

  api.nvim_win_set_cursor(self.view.win, { target, 0 })
end

-- ┏╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┓
-- ╏                                  QUICKFIX                                   ╏
-- ┗╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍╍┛

---@param is_loc? boolean
function Sidebar:__add_to_qf(is_loc)
  is_loc = is_loc or false

  local node = self:_current_node()
  if not node then
    return
  end

  local bufnr = self.code.buf
  local path = ref_path(node)
  if path then
    bufnr = vim.fn.bufadd(path)
  end

  if not buf_ok(bufnr) then
    notify('code buffer is no longer valid')
    return
  end
  vim.fn.bufload(bufnr)

  local src = api.nvim_buf_get_lines(bufnr, node.line, node.line + 1, false)[1] or ''
  local text = (node.icon or '') .. ' ' .. node.name .. '   ' .. vim.trim(src)

  utils.save_to_qf({
    items = { { bufnr = bufnr, lnum = node.line + 1, col = node.character + 1, text = text } },
    title = 'Outline',
  }, is_loc, 'a')

  local is_open = utils.is_vim_list_open()
  if not is_open then
    vim.cmd(is_loc and 'lopen' or 'copen')
    vim.cmd('wincmd p')
  end
end

function Sidebar:_save_to_qf()
  self:__add_to_qf(false)
end

return Sidebar
