local Picker = require('outline.pickers')
local Preview = require('outline.preview')
local View = require('outline.view')
local cfg = require('outline.config')
local folding = require('outline.folding')
local loading = require('outline.loading')
local parser = require('outline.parser')
local providers = require('outline.providers.init')
local symbols = require('outline.symbols')
local utils = require('outline.utils')

local strlen = vim.fn.strlen

---@class outline.Sidebar
local Sidebar = {}

---@class outline.SidebarCodeState
---@field win integer
---@field buf integer

---@class outline.Sidebar
---@field id integer
---@field view outline.View
---@field items outline.Symbol[]
---@field flats outline.FlatSymbol[]
---@field hovered outline.FlatSymbol[]
---@field original_cursor string
---@field code outline.SidebarCodeState
---@field augroup integer
---@field max_line_size integer
---@field provider? outline.Provider
---@field provider_info? table
---@field preview outline.Preview|outline.LivePreview
---@field _ref_cache table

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
  }, { __index = Sidebar })
end

function Sidebar:delete_autocmds()
  if self.augroup then
    vim.api.nvim_del_augroup_by_id(self.augroup)
  end
  self.augroup = nil
end

function Sidebar:reset_state()
  self.code = { buf = 0, win = 0 }
  self.items = {}
  self.flats = {}
  self.original_cursor = vim.o.guicursor
  self.provider = nil
  self.max_line_size = 0
  self:delete_autocmds()
end

function Sidebar:destroy()
  self:delete_autocmds()
  self.view = nil
  self.preview = nil
  self.items = nil
  self.flats = nil
  self.code = nil
  self.provider = nil
end

---@param opts table
function Sidebar:initial_setup(opts)
  self.code.win = vim.api.nvim_get_current_win()
  self.code.buf = vim.api.nvim_get_current_buf()

  local sc = opts.split_command or cfg.get_split_command()
  self.view:setup_view(sc)

  -- clear state when buffer is closed
  vim.api.nvim_buf_attach(self.view.buf, false, {
    on_detach = function(_, _)
      self:reset_state()
    end,
  })

  self:setup_keymaps()
  self:setup_buffer_autocmd()
  self:setup_attached_buffer_autocmd()
end

---Setup outline as a floating window.
---Called from open() when opts.float_win = true.
function Sidebar:initial_setup_float(opts)
  self.code.win = vim.api.nvim_get_current_win()
  self.code.buf = vim.api.nvim_get_current_buf()

  local float_opts =
    vim.tbl_deep_extend('force', cfg.o.outline_window.float or {}, opts.float_win_opts or {})

  self.view:setup_float_view(float_opts)
  self._is_float = true

  vim.api.nvim_buf_attach(self.view.buf, false, {
    on_detach = function(_, _)
      self._is_float = false
      self:reset_state()
    end,
  })

  -- Close float on WinLeave (user moves to another window).
  -- local float_win = self.view.win

  -- vim.schedule(function()
  --   local float_win = self.view.win
  --
  --   vim.api.nvim_create_autocmd('WinEnter', {
  --     once = true,
  --     callback = function()
  --       if vim.api.nvim_get_current_win() ~= float_win then
  --         self:close()
  --       end
  --     end,
  --   })
  -- end)

  -- vim.api.nvim_create_autocmd('WinLeave', {
  --   pattern = '*',
  --   callback = function(args)
  --     if args.match == tostring(self.view.win) then
  --       self:close()
  --     end
  --   end,
  -- })

  -- vim.api.nvim_create_autocmd('WinLeave', {
  --   callback = function()
  --     -- vim.fn.win_getid() masih mengembalikan window yang ditinggalkan saat WinLeave
  --     local leaving_win = vim.fn.win_getid()
  --     if self._is_float and leaving_win == self.view.win and self.view:is_open() then
  --       vim.schedule(function()
  --         self:close()
  --       end)
  --     end
  --   end,
  -- })

  self:setup_keymaps()
  self:setup_buffer_autocmd()
  self:setup_attached_buffer_autocmd()
end

---Handler for provider request_symbols when outline is opened for the first time.
---@param response? outline.ProviderSymbol[]
---@param opts? outline.OutlineOpts
function Sidebar:initial_handler(response, opts)
  if response == nil or type(response) ~= 'table' or self.view:is_open() then
    utils.echo('No response from provider when requesting symbols!')
    return
  end

  if not opts then
    opts = {}
  end

  self:initial_setup(opts)

  local items = parser.parse(response, self.code.buf)
  self.items = items

  self:_update_lines(true)
  if not cfg.o.outline_window.focus_on_open or not opts.focus_outline then
    vim.fn.win_gotoid(self.code.win)
  end
end

-- stylua: ignore start
---Convenience function for setup_keymaps
---@param cfg_name string Field in cfg.o.keymaps
---@param method string|function If string, field in Sidebar
---@param args any[] Passed to method
function Sidebar:nmap(cfg_name, method, args)
  local keys = cfg.o.keymaps[cfg_name]
  local fn

  if type(method) == 'string' then
    fn = function() Sidebar[method](self, unpack(args)) end
  else
    fn = function() method(unpack(args)) end
  end

  for _, key in ipairs(keys) do
    vim.keymap.set( 'n', key, fn,
      { silent = true, noremap = true, buffer = self.view.buf }
    )
  end
end

function Sidebar:setup_keymaps()
  for name, meth in pairs({
    show_help = { require('outline.help').show_keymap_help, {} },
    close = { function() self:close() end, {} },
    goto_location = { '_goto_location', { true } },
    peek_location = { '_goto_location', { false } },
    restore_location = { '_map_follow_cursor', {} },
    goto_and_close = { '_goto_and_close', {} },
    down_and_jump = { '_move_and_jump', { 'down' } },
    up_and_jump = { '_move_and_jump', { 'up' } },
    fold_toggle = { '_toggle_fold', {} },
    fold = { '_set_folded', { true } },
    unfold = { '_set_folded', { false } },
    fold_toggle_all = { '_toggle_all_fold', {} },
    fold_all = { '_set_all_folded', { true } },
    unfold_all = { '_set_all_folded', { false } },
    fold_reset = { '_set_all_folded', {} },
    cycle_fold_depth = { '_expand_autofold_depth', {} },
    open_in_vsplit = { '_open_with', { { mode = 'vsplit' } } },
    open_in_split = { '_open_with', { { mode = 'split' } } },
    open_in_tab = { '_open_with', { { mode = 'tabnew %' } } },
    open_in_float = { '_open_with', { { float = true } } },
    filter_symbols = { '_filter_kind_symbols', {} },
    freeze = { '_freeze', {} },
    refresh = { '_refresh', {true} },
    unfreeze = { '_thaw', {} },
    toggle_freeze = { '_toggle_freeze', {} },
    save_to_qf = { "_save_to_qf", {} },
    next_ref_node = { '_nav_ref_node', { true } },
    prev_ref_node = { '_nav_ref_node', { false } },
    reference_symbol = {
      providers.action, { self, 'show_references', { self } }
    },
    rename_symbol = {
      providers.action, { self, 'rename_symbol', { self } }
    },
    code_actions = {
      providers.action, { self, 'code_actions', { self } }
    },
    hover_symbol = {
      providers.action, { self, 'show_hover', { self } }
    },
  }) do
    ---@diagnostic disable-next-line param-type-mismatch
    self:nmap(name, meth[1], meth[2])
  end

  local toggle_preview
  if cfg.o.preview_window.auto_preview and cfg.o.preview_window.live then
    toggle_preview = { function() self.preview:focus() end, {} }
  else
    toggle_preview = { function() self.preview:toggle() end, {} }
  end
  self:nmap('toggle_preview', toggle_preview[1], toggle_preview[2])
end
-- stylua: ignore end

---Autocmds for the (current) outline buffer
function Sidebar:setup_buffer_autocmd()
  if cfg.o.preview_window.auto_preview then
    vim.api.nvim_create_autocmd('CursorMoved', {
      buffer = 0,
      callback = function()
        self.preview:show()
      end,
    })
  else
    vim.api.nvim_create_autocmd('CursorMoved', {
      buffer = 0,
      callback = function()
        self.preview:close()
      end,
    })
  end
  if cfg.o.outline_window.auto_jump then
    vim.api.nvim_create_autocmd('CursorMoved', {
      buffer = 0,
      callback = function()
        if self.provider then
          -- Don't use _goto_location because we don't want to auto-close
          self:__goto_location(false)
        end
      end,
    })
  end
  if cfg.o.outline_window.hide_cursor or type(cfg.o.outline_window.show_cursorline) == 'string' then
    -- Unfortunately guicursor is a global option, so we have to make sure to
    -- set and unset when cursor leaves the outline window.
    self:update_cursor_style()
    vim.api.nvim_create_autocmd('BufEnter', {
      buffer = 0,
      callback = function()
        self:update_cursor_style()
      end,
    })
    vim.api.nvim_create_autocmd('BufLeave', {
      buffer = 0,
      callback = function()
        self:reset_cursor_style()
      end,
    })

    vim.api.nvim_create_autocmd('BufDelete', {
      callback = function(ev)
        if self._symbols_cache then
          self._symbols_cache[ev.buf] = nil
        end
      end,
    })
  end
end

---Setup autocmds for the code buffer that the outline attached to
function Sidebar:setup_attached_buffer_autocmd()
  local code_buf = self.code.buf
  local events = cfg.o.outline_items.auto_update_events

  if cfg.o.outline_items.highlight_hovered_item or cfg.o.symbol_folding.auto_unfold_hover then
    if utils.str_or_nonempty_table(events.follow) then
      self.augroup = vim.api.nvim_create_augroup('outline_' .. self.id, { clear = true })
      vim.api.nvim_create_autocmd(events.follow, {
        group = self.augroup,
        buffer = code_buf,
        callback = function()
          self:_highlight_current_item(self.code.win, cfg.o.outline_items.auto_set_cursor)
        end,
      })
    end
  end

  -- Trigger a symbol re-request whenever the buffer changes (save, leaving
  -- insert mode, etc.) so the outline stays in sync with the latest symbols.
  if utils.str_or_nonempty_table(events.items) then
    if not self.augroup then
      self.augroup = vim.api.nvim_create_augroup('outline_' .. self.id, { clear = true })
    end
    vim.api.nvim_create_autocmd(events.items, {
      group = self.augroup,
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
  -- Still 'hide' cursor if show_cursorline set to false, because we've already
  -- warned the user during setup.
  local hide_cursor = type(cl) ~= 'string'

  if cl == 'focus_in_outline' or cl == 'focus_in_code' then
    utils.win_set_option(0, 'cursorline', cl == 'focus_in_outline')
    hide_cursor = cl == 'focus_in_outline'
  end

  -- Set cursor color to CursorLine in normal mode
  if hide_cursor then
    -- local cur = vim.o.guicursor:match('n.-:(.-)[-,]')
    local cur = vim.o.guicursor:match('n.-:([^,]+)')
    vim.opt.guicursor:append('n:' .. cur .. '-Cursorline')
  end
end

function Sidebar:reset_cursor_style()
  local cl = cfg.o.outline_window.show_cursorline

  if cl == 'focus_in_outline' or cl == 'focus_in_code' then
    utils.win_set_option(0, 'cursorline', cl ~= 'focus_in_outline')
  end
  -- vim.opt doesn't seem to provide a way to remove last item, like a pop()
  -- vim.o.guicursor = vim.o.guicursor:gsub(",n.-:.-$", "")
  vim.o.guicursor = self.original_cursor
end

---Set the cursor to current.line_in_outline and column to a convenient place
---@param current? outline.FlatSymbol
function Sidebar:update_cursor_pos(current)
  if not self.code.win or not self.view.win then
    return
  end

  local col = 0

  if not self.code.win or not self.view.win then
    return
  end

  local buf = vim.api.nvim_win_get_buf(self.code.win)
  if cfg.o.outline_items.show_symbol_lineno then
    -- Padding area between lineno column and start of guides
    col = #tostring(vim.api.nvim_buf_line_count(buf) - 1)
  end
  if
    current
    and vim.api.nvim_win_is_valid(self.code.win)
    and vim.api.nvim_win_is_valid(self.view.win)
  then -- Don't attempt to set cursor if the matching node is not found
    vim.api.nvim_win_set_cursor(self.view.win, { current.line_in_outline, col })
  end
end

---Calls build_outline and then calls update_cursor_pos if update_cursor is
---not false
---@param update_cursor? boolean
---@param set_cursor_to_node? outline.Symbol|outline.FlatSymbol
function Sidebar:_update_lines(update_cursor, set_cursor_to_node)
  local current = self:build_outline(set_cursor_to_node)
  if update_cursor ~= false then
    self:update_cursor_pos(current)
  end
end

---@return boolean new_buf
function Sidebar:refresh_setup()
  local curwin = vim.api.nvim_get_current_win()
  local curbuf = vim.api.nvim_get_current_buf()
  local newbuf = curbuf ~= self.code.buf

  self.code.win = curwin
  self.code.buf = curbuf
  self._retry_count = 0

  self:setup_attached_buffer_autocmd()
  return newbuf
end

---@param on_retry function
---@param on_give_up function
function Sidebar:_handle_empty_response(on_retry, on_give_up)
  self._retry_count = (self._retry_count or 0) + 1
  local retry_for_buf = self.code.buf

  if self._retry_count <= 5 then
    loading.set_loading(self.view.buf, true, true, 'Waiting for symbols ')
    vim.defer_fn(function()
      if self.view:is_open() then
        if vim.api.nvim_get_current_buf() ~= retry_for_buf then
          return
        end
        on_retry()
      end
    end, 500)
  else
    self._retry_count = 0
    on_give_up()
  end
end

---@param response outline.ProviderSymbol[]
function Sidebar:_handle_invalid_response(response)
  if response == nil or type(response) ~= 'table' then
    utils.echo('No response from provider when requesting symbols!')
    return false
  end
  return true
end

---@param prefix_msg string
---@param filter_text table
local function filter_text_msg(prefix_msg, filter_text)
  if not type(filter_text) == 'table' then
    return
  end

  local msg
  if #filter_text == 1 then
    msg = prefix_msg .. ' ' .. filter_text[1]
  else
    local items = {}
    for _, v in ipairs(filter_text) do
      table.insert(items, '  ' .. v)
    end
    msg = prefix_msg .. ':\n' .. table.concat(items, '\n')
  end
  return msg
end

---@param response outline.ProviderSymbol[]
---@param request_buf? integer The buffer that was active when the request was dispatched.
---                            When provided, stale responses (user already moved away) are dropped.
function Sidebar:refresh_handler(response, request_buf)
  if not self:_handle_invalid_response(response) then
    return
  end

  local curbuf = vim.api.nvim_get_current_buf()
  if curbuf == self.view.buf then
    return
  end

  -- Drop stale response: the user has already moved to a different buffer
  -- before the LSP replied. Without this guard, symbols from buffer B would
  -- be shown while the user is already on buffer A.
  if request_buf and curbuf ~= request_buf then
    -- Still cache the symbols for request_buf so they appear instantly if the
    -- user navigates back to it.
    if not vim.tbl_isempty(response) then
      self._symbols_cache = self._symbols_cache or {}
      local items = parser.parse(response, request_buf)
      if not vim.tbl_isempty(items) then
        self._symbols_cache[request_buf] = items
      end
    end
    return
  end

  -- Cache the previous buffer's symbols before updating code.buf
  self._symbols_cache = self._symbols_cache or {}
  if self.code.buf ~= 0 and not vim.tbl_isempty(self.items or {}) then
    self._symbols_cache[self.code.buf] = vim.deepcopy(self.items)
  end

  self.code.buf = curbuf

  if vim.tbl_isempty(response) then
    -- If a cache exists for this buffer, display it while waiting for the LSP
    if self._symbols_cache[curbuf] then
      loading.set_loading(self.view.buf, false, false)
      local newbuf = self:refresh_setup()
      self.items = self._symbols_cache[curbuf]
      local update_cursor = newbuf or cfg.o.outline_items.auto_set_cursor
      self:_update_lines(update_cursor)

      -- Keep retrying in the background to fetch the latest symbols updates.
      local retry_buf = curbuf
      vim.defer_fn(function()
        if self.view:is_open() and self.provider then
          self.provider.request_symbols(function(res)
            if self.view:is_open() and vim.api.nvim_get_current_buf() == retry_buf then
              self:refresh_handler(res, retry_buf)
            end
          end, nil, self.provider_info)
        end
      end, 500)
      return
    end

    local empty_retry_buf = curbuf
    self:_handle_empty_response(function()
      if self.view:is_open() and self.provider then
        self.provider.request_symbols(function(res)
          if self.view:is_open() then
            self:refresh_handler(res, empty_retry_buf)
          end
        end, nil, self.provider_info)
      end
    end, function()
      local filter_text = utils.render_filter_text(cfg)
      local msg = filter_text_msg('No symbols for', filter_text)
      loading.set_loading(self.view.buf, true, false, msg)
    end)
    return
  end

  self._retry_count = 0
  loading.set_loading(self.view.buf, false, false)

  local items = parser.parse(response, curbuf)
  if vim.tbl_isempty(items) then
    local filter_text = utils.render_filter_text(cfg)
    local msg = filter_text_msg('No symbols for', filter_text)
    loading.set_loading(self.view.buf, true, false, msg)
    return
  end

  loading.set_loading(self.view.buf, false, false)

  self._symbols_cache = self._symbols_cache or {}
  self._symbols_cache[curbuf] = nil

  local newbuf = self:refresh_setup()
  self:_merge_items(items)

  self._symbols_cache[curbuf] = vim.deepcopy(self.items)

  -- Re-inject any cached references for this buffer.
  -- Restores _ref_shown state for nodes matching by name+line after
  -- the user returns to this buffer from another buffer.
  if self._ref_cache then
    local function restore_refs(nodes)
      if not nodes then
        return
      end
      for _, node in ipairs(nodes) do
        local cache_key = tostring(curbuf) .. ':' .. tostring(node.line)
        local cached = self._ref_cache[cache_key]
        if cached and cached.node_name == node.name then
          node._ref_orig_children = cached.orig_children
          node._ref_shown = true
          node.children = cached.ref_children
          for _, child in ipairs(node.children) do
            child.parent = node
          end
          if folding.is_foldable(node) and folding.is_folded(node) then
            node.folded = false
          end
        end
        restore_refs(node.children)
      end
    end
    restore_refs(self.items)
  end

  local update_cursor = newbuf or cfg.o.outline_items.auto_set_cursor
  self:_update_lines(update_cursor)
end

---@param items outline.Symbol[]
function Sidebar:_merge_items(items)
  parser.merge_items_rec({ children = items }, { children = self.items })
end

local _refresh_timer = nil

---Re-request symbols from provider
---@param is_force boolean
---@param is_current boolean
function Sidebar:__refresh(is_force, is_current)
  -- When frozen, ignore all buffer-switch refresh requests.
  if not is_force and self._frozen then
    return
  end

  local buf = vim.api.nvim_get_current_buf()
  local focused_outline = self.view.buf == buf
  if (not is_force and focused_outline) or (not is_force and not self.view:is_open()) then
    return
  end
  local ft = utils.buf_get_option(buf, 'ft')
  local listed = utils.buf_get_option(buf, 'buflisted')
  if
    (not is_force and ft == 'OutlineHelp')
    -- or (not is_force and not (listed or ft == 'help' or ft == 'org'))
    or (not is_force and not listed)
  then
    return
  end

  local function __resend_request_symbols()
    -- utils.echo('Resend symbols') -- debug

    -- Pause auto-refresh while references are expanded on the attached buffer.
    -- Only guard when still on the same buffer; switching buffers must proceed.
    local cur = vim.api.nvim_get_current_buf()

    if cur == self.code.buf then
      for _, node in ipairs(self.flats or {}) do
        if node._ref_shown then
          return
        end
      end
    end

    if not self.provider then
      self.provider, self.provider_info = providers.find_provider()
    end

    if self.provider then
      local request_buf = self.code.buf

      self.provider.request_symbols(function(res)
        if not self.view:is_open() then
          return
        end

        -- Ignore stale LSP responses after buffer changes.
        if not vim.api.nvim_buf_is_valid(request_buf) then
          return
        end

        if vim.api.nvim_get_current_buf() ~= request_buf then
          return
        end

        self:refresh_handler(res, request_buf)
      end, nil, self.provider_info)
    end
  end

  if not is_force and is_current then
    __resend_request_symbols()
    return
  end

  if not is_force and (buf == self.code.buf) then
    return
  end

  if is_force then
    if self._frozen then
      self._frozen = false
      self:_freeze_indicator_close()
    end

    self:__clean_ref()

    if not self.provider then
      self.provider, self.provider_info = providers.find_provider()
    end
    if self.provider then
      local request_buf = self.code.buf
      self.provider.request_symbols(function(res)
        if self.view:is_open() then
          self:refresh_handler(res, request_buf)
        end
      end, nil, self.provider_info)
    end

    __resend_request_symbols()

    utils.echo('Outline refresh.')
    return
  end

  -- Debounce: wait 150ms
  if _refresh_timer then
    _refresh_timer:stop()
    _refresh_timer:close()
    _refresh_timer = nil
  end

  _refresh_timer = vim.loop.new_timer()
  if not _refresh_timer then
    return
  end

  _refresh_timer:start(
    150,
    0,
    vim.schedule_wrap(function()
      _refresh_timer = nil

      -- Re-check again after debounce
      local cur = vim.api.nvim_get_current_buf()
      if cur == self.code.buf or cur == self.view.buf then
        return
      end

      self.provider, self.provider_info = providers.find_provider()
      if self.provider then
        -- Capture which buffer this request was made for.
        -- refresh_handler must reject responses that arrive after the user has
        -- already moved to a different buffer (stale async response).
        local request_buf = cur
        self.provider.request_symbols(function(res)
          if self.view:is_open() then
            self:refresh_handler(res, request_buf)
          end
        end, nil, self.provider_info)
        return
      end
      self:refresh_setup()
      self:no_providers_ui()
    end)
  )
end

-- stylua: ignore start
---@param is_force? boolean
---@param is_current? boolean
function Sidebar:_refresh(is_force, is_current)
  is_force = is_force or false
  is_current = is_current or false
  (utils.debounce(function() self:__refresh(is_force, is_current) end, 100))()
end
-- stylua: ignore end

function Sidebar:no_providers_ui()
  self.view:rewrite_lines({ cfg.o.outline_window.no_provider_message })
  vim.api.nvim_win_set_cursor(self.view.win, { 1, 0 })
end

---Currently hovered node in outline
---@return outline.FlatSymbol|nil
function Sidebar:_current_node()
  if not self.view.win then
    return
  end

  local current_line = vim.api.nvim_win_get_cursor(self.view.win)[1]
  if self.flats then
    return self.flats[current_line]
  end
end

---@param code_win? integer
---@return integer
function Sidebar:__resolve_handle_code_win(code_win)
  code_win = code_win or self.code.win

  local target_buf, fname

  if self._frozen or self._freeze_snapshot then
    local snap = self._freeze_snapshot
    target_buf = snap.buf
    fname = snap.filename
  else
    target_buf = self.code.buf
    fname = vim.api.nvim_buf_get_name(target_buf)
  end

  if not vim.api.nvim_buf_is_valid(target_buf) and fname and fname ~= '' then
    vim.cmd.edit(vim.fn.fnameescape(fname))
    target_buf = vim.api.nvim_get_current_buf()
  end

  local curtab = vim.api.nvim_get_current_tabpage()
  local wins = vim.api.nvim_tabpage_list_wins(curtab)

  for _, w in ipairs(wins) do
    local w_buf = vim.api.nvim_win_get_buf(w)
    if w_buf == target_buf then
      code_win = w
      break
    end
  end

  if code_win and vim.api.nvim_win_is_valid(code_win) then
    self.code.win = code_win
    vim.api.nvim_win_set_buf(code_win, target_buf)
    return code_win
  end

  -- Fallback to another valid window if `code_win` still cannot be resolved.
  -- Find a replacement window when the resolved code window is invalid.
  local fallback_win = nil
  for _, w in ipairs(wins) do
    if w ~= self.view.win and vim.api.nvim_win_is_valid(w) then
      fallback_win = w
      break
    end
  end

  if fallback_win then
    code_win = fallback_win
    local buf_to_set = vim.api.nvim_buf_is_valid(target_buf) and target_buf
      or (fname and fname ~= '' and vim.fn.bufnr(fname) ~= -1 and vim.fn.bufnr(fname))
      or nil
    if buf_to_set then
      utils.echo('Previous code window was closed. Restoring code view.')

      -- unplan: add scratch buffer
      -- local scratch = vim.api.nvim_create_buf(false, true)
      -- vim.bo[scratch].bufhidden = 'hide'
      -- vim.bo[scratch].buftype = 'nofile'
      --
      -- code_win = vim.api.nvim_open_win(scratch, false, {
      --   win = fallback_win,
      --   split = 'right',
      -- })

      code_win = vim.api.nvim_open_win(buf_to_set, false, {
        win = fallback_win,
        split = 'right',
      })
      self.code.win = code_win
    end
  end

  return code_win
end

---@param change_focus boolean Whether to switch to code window after setting cursor
function Sidebar:__goto_location(change_focus)
  if not self.provider then
    return
  end
  local node = self:_current_node()
  if not node then
    return
  end

  if not vim.api.nvim_win_is_valid(self.code.win) then
    self.code.win = self:__resolve_handle_code_win(self.code.win)
  end

  -- Reference node pointing to a different file (e.g. from OutlineReferences).
  -- Strategy: open the file in code.win, freeze the outline so it keeps showing
  -- the original buffer's symbols, push the original position to the jumplist
  -- so <C-o> brings the user back seamlessly.
  if node._is_ref and node._ref_file then
    -- Push current position to jumplist before navigating away.
    vim.fn.win_execute(self.code.win, "normal! m'")

    -- Freeze outline on current buffer before switching files.
    if not self._frozen then
      self:_freeze()
    end

    -- Open the reference file in the code window (like :edit).
    vim.api.nvim_win_call(self.code.win, function()
      local ref_buf = vim.fn.bufnr(node._ref_file)
      if ref_buf ~= -1 then
        vim.api.nvim_win_set_buf(self.code.win, ref_buf)
      else
        local ok, err = pcall(vim.cmd, 'edit ' .. vim.fn.fnameescape(node._ref_file))
        if not ok then
          utils.echo('outline: cannot open reference file: ' .. (err or ''))
          return
        end
      end
    end)
  end

  -- XXX: There will be strange problems when using `nvim_buf_set_mark()`.
  vim.fn.win_execute(self.code.win, "normal! m'")

  utils.set_cursor_safe(self.code.win, node.line, node.character)

  --- Ensure unfold them all!
  vim.api.nvim_win_call(self.code.win, function()
    local fold_start = vim.fn.foldclosed(node.line)
    if fold_start ~= -1 then
      vim.cmd('normal! zO') -- "normal! zMzO"
    end
  end)

  if cfg.o.outline_window.center_on_jump then
    vim.fn.win_execute(self.code.win, 'normal! zz')
  end

  utils.flash_highlight(
    self.code.win,
    node.line + 1,
    cfg.o.outline_window.jump_highlight_duration,
    'OutlineJumpHighlight',
    { start_col = node.character, end_col = node.character + #node.name },
    'OutlineJumpHighlightNode'
  )

  if change_focus then
    vim.fn.win_gotoid(self.code.win)
    self._auto_open_line_folded(self, node)
  end
end

---Wraps __goto_location and handles auto_close.
---@see __goto_location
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

---Jump to location and close float (used as default <CR> action in float mode).
function Sidebar:_goto_and_close_float()
  if self._is_float then
    self:__goto_location(true)
    self:close()
  else
    self:__goto_location(true)
  end
end

---Goto location in code, run fn() then go back to outline.
---Like emacs save-excursion but here it's explicitly goto_location.
---@param fn function
function Sidebar:wrap_goto_location(fn)
  local pos = vim.api.nvim_win_get_cursor(0)
  self:__goto_location(true)
  fn()
  vim.fn.win_gotoid(self.view.win)
  vim.api.nvim_win_set_cursor(self.view.win, pos)
end

---@param direction "up"|"down"
function Sidebar:_move_and_jump(direction)
  local move = direction == 'down' and 1 or -1
  local cur = vim.api.nvim_win_get_cursor(0)
  cur[1] = cur[1] + move
  pcall(vim.api.nvim_win_set_cursor, 0, cur)
  self:__goto_location(false)
end

---This function increases the `autofold_depth` setting used for symbol folding.
---When the depth reaches the maximum value (5), it resets back to 1.
function Sidebar:_expand_autofold_depth()
  local fold_depth = cfg.o.symbol_folding.autofold_depth
  local max_fold = 5
  if max_fold == fold_depth then
    fold_depth = 1
  else
    fold_depth = fold_depth + 1
  end
  utils.echo('Using `fold depth`:' .. tostring(fold_depth))
  cfg.o.symbol_folding.autofold_depth = fold_depth
end

---@param move_cursor boolean
function Sidebar:_toggle_fold(move_cursor)
  if not self.provider then
    return
  end
  local node = self:_current_node()
  if not node then
    return
  end

  if not vim.api.nvim_win_is_valid(self.code.win) then
    self.code.win = self:__resolve_handle_code_win(self.code.win)
  end

  local is_folded = folding.is_folded(node)

  if folding.is_foldable(node) then
    self:_set_folded(not is_folded, move_cursor)
    return
  end
  self:_set_folded(is_folded, move_cursor)
end

---@param folded boolean
---@param move_cursor? boolean
---@param node_index? integer
function Sidebar:_set_folded(folded, move_cursor, node_index)
  if not self.provider then
    return
  end
  local node = self.flats[node_index] or self:_current_node()
  local changed = (folded ~= folding.is_folded(node))

  if folding.is_foldable(node) and changed then
    node.folded = folded

    if move_cursor then
      vim.api.nvim_win_set_cursor(self.view.win, { node_index, 0 })
    end

    self:_update_lines(false)
  elseif node.parent then
    local parent_node = self.flats[node.parent.line_in_outline]

    if parent_node then
      self:_set_folded(folded, not parent_node.folded and folded, parent_node.line_in_outline)
    end
  end
end

---@param nodes outline.Symbol[]
function Sidebar:_toggle_all_fold(nodes)
  if not self.provider then
    return
  end
  nodes = nodes or self.items
  local folded = true

  for _, node in ipairs(nodes) do
    if folding.is_foldable(node) and not folding.is_folded(node) then
      folded = false
      break
    end
  end

  self:_set_all_folded(not folded, nodes)
end

---@param folded? boolean
---@param nodes? outline.Symbol[]
function Sidebar:_set_all_folded(folded, nodes)
  if not self.provider then
    return
  end
  local stack = { nodes or self.items }
  local current = self:_current_node()
  if not current then
    return
  end

  while #stack > 0 do
    local current_nodes = table.remove(stack, #stack)
    for _, node in ipairs(current_nodes) do
      node.folded = folded
      if node.children then
        stack[#stack + 1] = node.children
      end
    end
  end

  self:_update_lines(true, current)
end

function Sidebar:has_code_win()
  return self.code.win
    and self.code.buf
    and self.code.win ~= 0
    and self.code.buf ~= 0
    and vim.api.nvim_win_is_valid(self.code.win)
    and vim.api.nvim_buf_is_valid(self.code.buf)
end

---@see outline.follow_cursor
---@param opts? outline.OutlineOpts
---@return boolean ok
function Sidebar:follow_cursor(opts)
  if not self.view:is_open() then
    return false
  end

  if self:has_code_win() then
    self:_highlight_current_item(self.code.win, true)
  else
    return false
  end

  if not opts then
    opts = { focus_outline = true }
  end

  if opts.focus_outline then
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
  if self.view:is_open() then
    self:close()
    return false
  else
    self:open(opts)
    return true
  end
end

---@see outline.open_outline
---@param opts? outline.OutlineOpts
function Sidebar:open(opts)
  if not opts then
    opts = { focus_outline = true }
  end

  self:__clean_ref()

  if self._frozen then
    self:_thaw()
  end

  if not self.view:is_open() then
    -- Cleanup ghost buffer — use exact suffix match to avoid deleting
    -- sibling buffers (e.g. OUTLINE_FLOAT_1 vs OUTLINE_1).
    local tab = vim.api.nvim_get_current_tabpage()
    local exact_name = opts.float_win and ('OUTLINE_FLOAT_' .. tostring(tab))
      or ('OUTLINE_' .. tostring(tab))
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      local bname = vim.api.nvim_buf_get_name(buf)
      if bname:match(exact_name .. '$') then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end

    self.preview.s = self
    self.provider, self.provider_info = providers.find_provider()

    -- Open window first: float or split
    if opts.float_win then
      self:initial_setup_float(opts)
    else
      self:initial_setup(opts)
    end
    loading.set_loading(self.view.buf, true, true, 'Waiting for symbols ')

    if self.provider then
      self.provider.request_symbols(function(response)
        self:initial_populate(response, opts)
      end, opts, self.provider_info)
    else
      loading.set_loading(self.view.buf, false, false)
      self:no_providers_ui()
    end

    if opts.float_win then
      self:focus()
    elseif not cfg.o.outline_window.focus_on_open or not opts.focus_outline then
      vim.fn.win_gotoid(self.code.win)
    end
  else
    if opts.float_win then
      self:focus()
    elseif cfg.o.outline_window.focus_on_open and opts.focus_outline then
      self:focus()
    end
  end
end

---@param opts outline.OutlineOpenWith
function Sidebar:_open_with(opts)
  if not opts then
    return
  end

  if not self.provider then
    return
  end

  local node = self:_current_node()
  if not node then
    return
  end

  if not vim.api.nvim_win_is_valid(self.code.win) then
    self.code.win = self:__resolve_handle_code_win(self.code.win)
  end

  if opts.float then
    if not self.preview.s then
      self.preview.s = self
    end

    if not self.code.win then
      self.code.win = vim.api.nvim_get_current_win()
    end

    self.preview:toggle()
    self.preview:focus()
    return
  end

  vim.api.nvim_set_current_win(self.code.win)

  vim.cmd(opts.mode)
  vim.cmd('wincmd =')

  local curwin = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_win(curwin)
  self.code.win = curwin

  local change_focus = true
  self:__goto_location(change_focus)
end

---@param response outline.ProviderSymbol[]
function Sidebar:initial_populate(response, opts)
  loading.set_loading(self.view.buf, false, false)
  if not self:_handle_invalid_response(response) then
    return
  end
  if not opts then
    opts = {}
  end

  if vim.tbl_isempty(response) then
    self:_handle_empty_response(function()
      if self.provider then
        self.provider.request_symbols(function(res)
          self:initial_populate(res, opts)
        end, opts, self.provider_info)
      end
    end, function()
      loading.set_loading(self.view.buf, true, false, 'No symbols found')
    end)
    return
  end

  self._retry_count = 0
  local items = parser.parse(response, self.code.buf)
  self.items = items
  self:_update_lines(true)
  if not cfg.o.outline_window.focus_on_open or not opts.focus_outline then
    vim.fn.win_gotoid(self.code.win)
  end
end

function Sidebar:_filter_kind_symbols()
  Picker.select_symbols(cfg, self)
end

---@see outline.close_outline
function Sidebar:close()
  local code_win = self.code.win
  self:_freeze_indicator_close()
  self:__clean_ref()
  self.view:close()
  self.preview:close()
  vim.fn.win_gotoid(code_win)
end

---@see outline.focus_outline
---@return boolean is_open
function Sidebar:focus()
  if self.view:is_open() then
    vim.fn.win_gotoid(self.view.win)
    return true
  end
  return false
end

---@see outline.focus_code
---@return boolean ok
function Sidebar:focus_code()
  -- If the outline is frozen, restore exactly the buffer + cursor position
  -- that was saved at freeze time, regardless of where the user has navigated
  -- since. This is more reliable than <C-o> which depends on jumplist state.
  if self._frozen and self._freeze_snapshot then
    local snap = self._freeze_snapshot
    self:_thaw()

    -- Restore the exact buffer + cursor from the freeze snapshot.
    -- Three cases:
    --   1. Buffer still loaded and valid -> set it directly.
    --   2. Buffer valid but unloaded (bufloaded=false) -> re-open via filename.
    --   3. Buffer wiped/deleted -> re-open via filename.
    local target_buf = snap.buf

    local fname
    if vim.api.nvim_buf_is_valid(target_buf) then
      fname = vim.api.nvim_buf_get_name(target_buf)
    end
    if not fname or fname == '' then
      fname = snap.filename
    end

    if fname and fname ~= '' then
      if not self:has_code_win() then
        self.code.win = vim.api.nvim_get_current_win()
      end

      vim.api.nvim_win_call(self.code.win, function()
        local ref_buf = vim.fn.bufnr(fname)
        if ref_buf ~= -1 then
          vim.api.nvim_win_set_buf(self.code.win, ref_buf)
        else
          ---@diagnostic disable-next-line: param-type-mismatch
          local ok, err = pcall(vim.cmd, 'edit ' .. vim.fn.fnameescape(fname))
          if not ok then
            utils.echo('outline: cannot focus code: ' .. (err or ''))
            return
          end
        end
      end)
      target_buf = vim.api.nvim_win_get_buf(self.code.win)
    end

    if vim.api.nvim_buf_is_valid(target_buf) then
      vim.api.nvim_win_set_buf(self.code.win, target_buf)
      -- Cursor row must be within the buffer's line count after restore.
      local line_count = vim.api.nvim_buf_line_count(target_buf)
      local row = math.min(snap.cursor[1], line_count)
      vim.api.nvim_win_set_cursor(self.code.win, { row, snap.cursor[2] })
      if cfg.o.outline_window.center_on_jump then
        vim.fn.win_execute(self.code.win, 'normal! zz')
      end
    end
  end

  vim.fn.win_gotoid(self.code.win)
  return true
end

---@see outline.focus_toggle
---@return boolean ok
function Sidebar:focus_toggle()
  if self.view:is_open() and self:has_code_win() then
    local winid = vim.fn.win_getid()
    if winid == self.code.win then
      vim.fn.win_gotoid(self.view.win)
    else
      vim.fn.win_gotoid(self.code.win)
    end
    return true
  end
  return false
end

---Whether the outline window is currently open.
---@return boolean is_open
function Sidebar:is_open()
  return self.view:is_open()
end

function Sidebar:has_focus()
  local winid = vim.fn.win_getid()
  return self.view:is_open() and winid == self.view.win
end

---@param node? outline.FlatSymbol[]
function Sidebar:_auto_open_line_folded(node)
  node = node or self:_current_node()
  if not node then
    return
  end
  vim.schedule(function()
    local fold_start = vim.fn.foldclosed(node.line + 1)
    if fold_start ~= -1 then
      vim.cmd('silent! foldopen!')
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
  -- exit early if view is closed or dynamic changing is disabled
  if not self.view:is_open() or not cfg.o.outline_window.auto_width.enabled then
    return
  end

  -- Add some padding respecting min-max constraints
  local padding = 2
  local min_width = cfg.o.outline_window.width
  local configured_max_width = cfg.o.outline_window.auto_width.max_width

  local max_width
  if cfg.o.outline_window.relative_width then
    max_width = math.floor(vim.o.columns * (configured_max_width / 100))
  else
    max_width = configured_max_width
  end

  local new_width = math.min(max_width, math.max(min_width, self.max_line_size + padding))

  -- Only resize if change is significant (avoid constant small adjustments, have padding for that)
  local current_width = vim.api.nvim_win_get_width(self.view.win)
  if math.abs(new_width - current_width) > 1 then
    vim.api.nvim_win_set_width(self.view.win, new_width)
  end
end

function Sidebar:_highlight_current_item(winnr, update_cursor)
  local has_provider = self:has_provider()
  local has_outline_open = self.view:is_open()
  local current_buffer_is_outline = self.view.buf == vim.api.nvim_get_current_buf()

  if not has_provider then
    return
  end

  if current_buffer_is_outline and not winnr then
    -- Don't update cursor pos and content if they are navigating the outline.
    -- Winnr may be given when user explicitly wants to restore location
    -- (follow_cursor), or through the open handler.
    return
  end

  if not has_outline_open and not winnr then
    -- Outline not open and no code window given
    return
  end

  local valid_code_win = vim.api.nvim_win_is_valid(self.code.win)
  local valid_winnr = winnr and vim.api.nvim_win_is_valid(winnr)

  if not valid_code_win then
    -- Definetely don't attempt to update anything if code win is no longer valid
    return
  end

  if not valid_winnr then
    return
  elseif winnr ~= self.code.win then
    -- Both valid, but given winnr ~= known code win.
    -- Best not to handle this situation at all to prevent any unwanted side
    -- effects
    return
  end

  self:_update_lines(update_cursor)
end

---The quintessential function of this entire plugin. Clears virtual text,
---parses each node and replaces old lines with new lines to be written for the
---outline buffer.
---
---Handles highlights, virtual text, and of course lines of outline to write.
---@note Ensure new outlines are already set to `self.items` before calling
---this function. `self.flats` will be overwritten and current line is obtained
---from `win_get_cursor` using `self.code.win`.
---@param find_node? outline.FlatSymbol|outline.Symbol Find a given node rather than node matching cursor position in codewin
---@return outline.FlatSymbol|nil set_cursor_to_this_node
function Sidebar:build_outline(find_node)
  if not vim.api.nvim_win_is_valid(self.code.win) then
    return
  end
  ---@type integer 0-indexed
  local hovered_line = vim.api.nvim_win_get_cursor(self.code.win)[1] - 1

  -- Pre-pass: reset and mark hovered ancestors in the tree before iteration
  local function reset_and_mark(items)
    for _, item in ipairs(items) do
      item.hovered_ancestor = false
      if item.children then
        reset_and_mark(item.children)
      end
    end
  end

  local function mark_ancestors(items)
    for _, item in ipairs(items) do
      local function has_hovered_descendant(node)
        if
          node.line == hovered_line
          or (
            node.range_start
            and node.range_end
            and hovered_line >= node.range_start
            and hovered_line <= node.range_end
          )
        then
          return true
        end
        if node.children then
          for _, child in ipairs(node.children) do
            if has_hovered_descendant(child) then
              return true
            end
          end
        end
        return false
      end

      -- Cek children langsung, tanpa guard
      if item.children then
        for _, child in ipairs(item.children) do
          if has_hovered_descendant(child) then
            item.hovered_ancestor = true
            break
          end
        end
        mark_ancestors(item.children)
      end
    end
  end

  reset_and_mark(self.items)
  mark_ancestors(self.items)

  self.hovered = {} -- reset first

  ---@type outline.FlatSymbol Deepest visible matching node to set cursor
  local put_cursor
  self.flats = {}
  local line_count = 0
  local lines = {} ---@type string[]
  local details = {} ---@type string[]
  local linenos = {} ---@type string[]
  local hl = {} ---@type outline.HL[]

  -- Reset every update as largest line recorded could have shrunk
  self.max_line_size = 0

  -- Find the prefix for each line needed for the lineno space.
  -- Use [max width of [max_line-1]] + 1 space padding.
  -- -1 because if max_width is a power of ten, don't shift the entire lineno
  -- column by the right just because the last line number requires an extra
  -- digit. i.e.: If max_width is 1000, the lineno column will take up 3
  -- columns to fill the digits, and 1 padding on the right. The 1000 can fit
  -- perfectly there.
  local lineno_offset = 0
  local lineno_prefix = ''
  local lineno_max_width = #tostring(vim.api.nvim_buf_line_count(self.code.buf) - 1)
  if cfg.o.outline_items.show_symbol_lineno then
    lineno_offset = math.max(2, lineno_max_width) + 1
    lineno_prefix = string.rep(' ', lineno_offset)
  end

  -- Closures for convenience
  local function save_guide_hl(from, to)
    table.insert(hl, {
      line = line_count,
      name = 'OutlineGuides',
      from = from,
      to = to,
    })
  end
  local function save_fold_hl(from, to)
    table.insert(hl, {
      line = line_count,
      name = 'OutlineFoldMarker',
      from = from,
      to = to,
    })
  end

  local guide_markers = cfg.o.guides.markers and cfg.o.guides.markers or {}
  local fold_markers = cfg.o.symbol_folding.markers

  for node in parser.preorder_iter(self.items) do
    line_count = line_count + 1
    node.line_in_outline = line_count
    table.insert(self.flats, node)

    node.hovered = false
    if
      node.line == hovered_line
      or (hovered_line >= node.range_start and hovered_line <= node.range_end)
    then
      -- Not setting for children, but it works because when unfold is called
      -- this function is called again anyway.
      node.hovered = true
      table.insert(self.hovered, node)
      if not find_node then
        put_cursor = node
      end
    end

    if node.hovered_ancestor and not node.hovered then
      table.insert(self.hovered, node)
    end

    if find_node and find_node == node then
      ---@diagnostic disable-next-line: cast-local-type
      put_cursor = find_node
    end

    table.insert(details, node.detail or '')
    local lineno = tostring(node.range_start + 1)
    local leftpad = string.rep(' ', lineno_max_width - #lineno)
    table.insert(linenos, leftpad .. lineno)

    -- Make the guides for the line prefix
    local pref = utils.str_to_table(string.rep(' ', node.depth))
    local fold_marker_width = 0

    if folding.is_foldable(node) then
      -- Add fold marker
      local marker = fold_markers[2]
      if folding.is_folded(node) then
        marker = fold_markers[1]
      end
      pref[#pref] = marker
      fold_marker_width = strlen(marker)
    else
      -- Rightmost guide for the direct parent, only added if fold marker is
      -- not added
      if node.depth > 1 then
        local marker = guide_markers.middle
        if node.isLast then
          marker = guide_markers.bottom
        end
        pref[#pref] = marker
      end
    end

    -- Add vertical guides to the left, for all parents that isn't the last
    -- sibling. Iter from first grandparent until second last ancestor (last
    -- ancestor is the entire outline itself, it should not have a vertical
    -- guide).
    local iternode = node
    for i = node.depth - 1, 2, -1 do
      iternode = iternode.parent_node
      if not iternode.isLast then
        pref[i] = guide_markers.vertical
      end
    end

    -- Finished with guide prefix. Now join all prefix chars by a space
    local pref_str = table.concat(pref, ' ')
    local total_pref_len = lineno_offset + #pref_str

    -- Guide hl goes from start of prefix till before the fold marker, if any.
    -- Fold hl goes from start of fold marker until before the icon.
    save_guide_hl(lineno_offset, total_pref_len - fold_marker_width)
    if fold_marker_width > 0 then
      save_fold_hl(total_pref_len - fold_marker_width, total_pref_len + 1)
    end

    local line = lineno_prefix .. pref_str
    local icon_pref = 0
    local node_icon = node.icon or ''
    if node_icon ~= '' then
      line = line .. ' ' .. node_icon
      icon_pref = 1
    end
    line = line .. ' ' .. node.name

    -- Start from left of icon col
    local hl_start = #pref_str + #lineno_prefix + icon_pref
    local hl_end = hl_start + #node_icon -- until after icon
    local kind_entry = symbols.kinds[node.kind]
    local icon_entry = kind_entry and cfg.o.symbols.icons[kind_entry]
    -- For reference nodes: use icon_hl from config if set, otherwise
    -- fall back to parent symbol kind color (nil = inherit).
    local hl_type
    if node._is_ref and cfg.o.references and cfg.o.references.icon_hl then
      hl_type = cfg.o.references.icon_hl
    else
      hl_type = icon_entry and icon_entry.hl or 'Normal'
    end
    -- stylua: ignore start
    table.insert(hl, {
      line = line_count, name = hl_type,
      from = hl_start, to = hl_end,
    })
    -- stylua: ignore end
    -- Prefix length is from start until the beginning of the node.name, used
    -- for hover highlights.
    node.prefix_length = hl_end + 1

    -- Each line passed to nvim_buf_set_lines cannot contain newlines
    line = line:gsub('\n', ' ')
    table.insert(lines, line)

    if cfg.o.outline_window.auto_width.enabled then
      local line_width = vim.fn.strwidth(line)
      if cfg.o.outline_window.auto_width.include_symbol_details and node.detail then
        line_width = line_width + vim.fn.strwidth(node.detail)
      end
      self.max_line_size = math.max(self.max_line_size, line_width)
    end
  end

  -- Update window width if needed
  self:update_width()

  -- PERF:
  -- * Is setting individual lines is not as good as rewriting entire buffer?
  --   That way we can set all highlights and virtual text together without
  --   requiring extra O(n) iterations.
  -- * Is there a significant difference if new lines are set first, on top
  --   of old highlights, before resetting the highlights? (Rather than doing
  --   like below)
  self.view:clear_all_ns()
  self.view:rewrite_lines(lines)
  self.view:add_hl_and_ns(hl, self.flats, details, linenos)

  -- Add virt_text marker on nodes that have references expanded.
  if self.view.buf and vim.api.nvim_buf_is_valid(self.view.buf) then
    local ref_marker = (cfg.o.references and cfg.o.references.marker) or ' 󰆽'
    local ref_marker_hl = (cfg.o.references and cfg.o.references.marker_hl) or 'DiagnosticHint'
    local hl_mod = require('outline.highlight')
    for _, node in ipairs(self.flats) do
      if node._ref_shown then
        vim.api.nvim_buf_set_extmark(self.view.buf, hl_mod.ns.vt, node.line_in_outline - 1, -1, {
          virt_text = { { ref_marker, ref_marker_hl } },
          virt_text_pos = 'eol',
          hl_mode = 'combine',
        })
      end
    end
  end
  return put_cursor
end

-- ├─────────────────────────────────┤ Freeze ├─────────────────────────────────┤

---@param float_win integer
---@param parent_win integer
---@param anchor string
---@param row_offset integer
local function _freeze_indicator_update(float_win, parent_win, anchor, row_offset)
  if not float_win or not vim.api.nvim_win_is_valid(float_win) then
    return
  end

  if not parent_win or not vim.api.nvim_win_is_valid(parent_win) then
    return
  end

  local col = (anchor == 'SE' or anchor == 'NE') and vim.api.nvim_win_get_width(parent_win) or 0
  local row = (anchor == 'SE' or anchor == 'SW')
      and vim.api.nvim_win_get_height(parent_win) - row_offset
    or row_offset

  vim.api.nvim_win_set_config(float_win, {
    relative = 'win',
    win = parent_win,
    anchor = anchor,
    row = row,
    col = col,
  })
end

---Freeze the outline: stop following/watching buffer changes.
function Sidebar:_freeze_indicator_open()
  -- Close any existing indicator first.
  self:_freeze_indicator_close()
  self._freeze_indicator_autocmds = {}

  if not self.view:is_open() or not vim.api.nvim_win_is_valid(self.view.win) then
    return
  end

  local icon = cfg.o.frozen_indicator and cfg.o.frozen_indicator.icon or ' ' -- \uf0ca nf icon, fallback ''
  icon = icon .. vim.api.nvim_buf_get_name(self.code.buf):match('([^/\\]+)$')
    or tostring(self.code.buf)

  local sepBack = (cfg.o.frozen_indicator and cfg.o.frozen_indicator.sep)
      and cfg.o.frozen_indicator.sep.back
    or ''
  local sepFront = (cfg.o.frozen_indicator and cfg.o.frozen_indicator.sep)
      and cfg.o.frozen_indicator.sep.front
    or ''

  -- Determine corner: opposite side to outline position so it doesn't
  -- overlap the tree text. User can override via cfg.o.frozen_indicator.anchor.
  local outline_pos = (cfg.o.outline_window and cfg.o.outline_window.position) or 'left'
  local default_anchor = outline_pos == 'left' and 'SE' or 'SW'
  local anchor = (cfg.o.frozen_indicator and cfg.o.frozen_indicator.anchor) or default_anchor
  if anchor == 'SW' or anchor == 'SE' then
    if anchor == 'SW' then
      sepBack = '█'
      sepFront = sepFront
    else
      sepBack = sepBack
      sepFront = '█'
    end
  else
    if anchor == 'NE' then
      sepBack = sepBack
      sepFront = '█'
    else
      sepBack = '█'
      sepFront = sepFront
    end
  end
  local text = sepBack .. icon .. sepFront

  local col = (anchor == 'SE' or anchor == 'NE') and vim.api.nvim_win_get_width(self.view.win) or 0
  local row_offset = (cfg.o.frozen_indicator and cfg.o.frozen_indicator.row_offset) or 0
  local row = (anchor == 'SE' or anchor == 'SW')
      and vim.api.nvim_win_get_height(self.view.win) - row_offset
    or row_offset
  local width = vim.fn.strdisplaywidth(text)
  local height = 1

  local hl_bg_group = (cfg.o.frozen_indicator and cfg.o.frozen_indicator.hl_bg.group)
    or 'WarningMsg'
  local hl_bg_attr = (cfg.o.frozen_indicator and cfg.o.frozen_indicator.hl_bg.attr) or 'bg'

  local hl_fg_group = (cfg.o.frozen_indicator and cfg.o.frozen_indicator.hl_fg.group)
    or 'WarningMsg'
  local hl_fg_attr = (cfg.o.frozen_indicator and cfg.o.frozen_indicator.hl_fg.attr) or 'bg'

  local get_hl = function(group)
    return vim.api.nvim_get_hl(0, { name = group })
  end

  local fg = get_hl(hl_fg_group)[hl_fg_attr]
  local bg = get_hl(hl_bg_group)[hl_bg_attr]
  local hl_bg = bg
  local hl_fg = fg

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { text })

  local ns = vim.api.nvim_create_namespace('freeze_indicator')

  vim.api.nvim_set_hl(0, 'OutlineFrozen', {
    fg = hl_fg,
    bg = hl_bg,
    bold = true,
  })

  vim.api.nvim_set_hl(0, 'OutlineFrozenSep', {
    fg = hl_bg,
  })

  local segments = {
    { text = sepBack, hl = 'OutlineFrozenSep' },
    { text = icon, hl = 'OutlineFrozen' },
    { text = sepFront, hl = 'OutlineFrozenSep' },
  }

  local current_byte = 0
  for _, segment in ipairs(segments) do
    local byte_len = #segment.text

    vim.api.nvim_buf_set_extmark(buf, ns, 0, current_byte, {
      end_row = 0,
      end_col = current_byte + byte_len,
      hl_group = segment.hl,
    })

    current_byte = current_byte + byte_len
  end

  vim.api.nvim_set_option_value('modifiable', false, { buf = buf })
  vim.api.nvim_set_option_value('bufhidden', 'wipe', { buf = buf })

  local win = vim.api.nvim_open_win(buf, false, {
    relative = 'win',
    win = self.view.win,
    anchor = anchor,
    row = row,
    col = col,
    width = width,
    height = height,
    style = 'minimal',
    focusable = false,
    zindex = 50,
  })

  local winhl = (cfg.o.frozen_indicator and #cfg.o.frozen_indicator.winhl > 0)
      and cfg.o.frozen_indicator.winhl
    or 'Normal:Normal,' .. 'FloatBorder:Normal,'
  vim.api.nvim_set_option_value('winhighlight', winhl, { win = win, scope = 'local' })

  self._freeze_indicator_win = win
  self._freeze_indicator_buf = buf

  local aucmd_1 = vim.api.nvim_create_autocmd('WinResized', {
    callback = function()
      if not self.view.win then
        self:_freeze_indicator_close()
        return
      end
      _freeze_indicator_update(win, self.view.win, anchor, row_offset)
    end,
  })

  local autcmd_2 = vim.api.nvim_create_autocmd('VimResized', {
    callback = function()
      if not self.view.win then
        self:_freeze_indicator_close()
        return
      end
      _freeze_indicator_update(win, self.view.win, anchor, row_offset)
    end,
  })

  self._freeze_indicator_autocmds = { autcmd_2, aucmd_1 }
end

---Close the freeze indicator popup if open.
function Sidebar:_freeze_indicator_close()
  if self._freeze_indicator_win and vim.api.nvim_win_is_valid(self._freeze_indicator_win) then
    pcall(vim.api.nvim_win_close, self._freeze_indicator_win, true)
  end

  if self._freeze_indicator_autocmds then
    for _, id in ipairs(self._freeze_indicator_autocmds) do
      pcall(vim.api.nvim_del_autocmd, id)
    end
  end

  self._freeze_indicator_autocmds = nil
  self._freeze_indicator_win = nil
  self._freeze_indicator_buf = nil
end

function Sidebar:_freeze()
  self._frozen = true
  -- Snapshot the exact buffer + cursor position at freeze time.
  -- focus_code() uses this to restore precisely here, regardless of
  -- where the user navigates to after jumping to a reference.
  self._freeze_snapshot = {
    buf = self.code.buf,
    -- Store filename as fallback: if the buffer is deleted/wiped after freeze,
    -- focus_code() can still re-open the file from disk.
    filename = vim.api.nvim_buf_get_name(self.code.buf),
    cursor = vim.api.nvim_win_is_valid(self.code.win) and vim.api.nvim_win_get_cursor(
      self.code.win
    ) or { 1, 0 },
  }
  -- Detach the follow-cursor augroup so cursor movement in other buffers
  -- no longer highlights or refreshes the outline.
  if self.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, self.augroup)
    self.augroup = nil
  end
  -- Cancel any pending debounce refresh timer.
  if _refresh_timer then
    _refresh_timer:stop()
    _refresh_timer:close()
    _refresh_timer = nil
  end
  local name = vim.api.nvim_buf_get_name(self.code.buf):match('([^/\\]+)$')
    or tostring(self.code.buf)
  utils.echo('Outline frozen on: ' .. name)
  self:_freeze_indicator_open()
end

---Thaw a frozen outline: resume normal follow/watch behaviour.
function Sidebar:_thaw()
  self._frozen = false
  self:_freeze_indicator_close()
  -- Re-attach follow-cursor autocmds for the current code buffer.
  self:setup_attached_buffer_autocmd()

  if not vim.api.nvim_win_is_valid(self.code.win) then
    self.code.win = self:__resolve_handle_code_win(self.code.win)
  else
    -- Immediately refresh to pick up wherever the user currently is.
    self:__refresh(false, false)
  end

  utils.echo('Outline unfrozen.')
end

---Toggle freeze state.
---@return boolean frozen Whether the outline is now frozen.
function Sidebar:_toggle_freeze()
  if self._frozen then
    self:_thaw()
    return false
  else
    self:_freeze()
    return true
  end
end

---Clean all expanded references and their cache for self.code.buf.
function Sidebar:__clean_ref()
  -- Clear cache entries first
  if self._ref_cache then
    local buf_prefix = tostring(self.code.buf) .. ':'
    for k in pairs(self._ref_cache) do
      if k:sub(1, #buf_prefix) == buf_prefix then
        self._ref_cache[k] = nil
      end
    end
  end

  -- Recursively restore original children for any _ref_shown node
  local function clean(nodes)
    if not nodes then
      return
    end
    for _, node in ipairs(nodes) do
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

  -- Clear virt_text extmarks for ref markers directly from the namespace.
  -- This is necessary when __clean_ref is called before the outline window
  -- is open (e.g. on Outline! re-open), where _update_lines cannot run yet.
  local hl_mod = require('outline.highlight')
  if self.view and self.view.buf and vim.api.nvim_buf_is_valid(self.view.buf) then
    vim.api.nvim_buf_clear_namespace(self.view.buf, hl_mod.ns.vt, 0, -1)
  end

  if self.view:is_open() then
    self:_update_lines(false)
  end
end

---Navigate to the next or previous node that has references expanded.
---@param next boolean true = next, false = previous
function Sidebar:_nav_ref_node(next)
  if not self.view:is_open() then
    return
  end

  -- Collect all outline lines where a node has _ref_shown = true.
  local ref_lines = {}
  for _, node in ipairs(self.flats or {}) do
    if node._ref_shown and node.line_in_outline then
      table.insert(ref_lines, node.line_in_outline)
    end
  end

  if #ref_lines == 0 then
    utils.echo('No expanded references in outline.')
    return
  end

  local cur = vim.api.nvim_win_get_cursor(self.view.win)[1]
  local target

  if next then
    -- Find first ref_line strictly after cursor.
    for _, ln in ipairs(ref_lines) do
      if ln > cur then
        target = ln
        break
      end
    end
    if not target then
      target = ref_lines[1]
    end
  else
    -- Find last ref_line strictly before cursor.
    for i = #ref_lines, 1, -1 do
      if ref_lines[i] < cur then
        target = ref_lines[i]
        break
      end
    end
    if not target then
      target = ref_lines[#ref_lines]
    end
  end

  if target and vim.api.nvim_win_is_valid(self.view.win) then
    vim.api.nvim_win_set_cursor(self.view.win, { target, 0 })
  end
end

-- ├────────────────────────────────┤ Quickfix ├────────────────────────────────┤

---@param is_loc? boolean
function Sidebar:__add_to_qf(is_loc)
  is_loc = is_loc or false

  if not self.view.win then
    return
  end

  local node = self:_current_node()
  if not node then
    return
  end

  local line = node.line + 1
  local col = node.character + 1

  local buf = vim.api.nvim_win_get_buf(self.code.win)
  local lnum = tonumber(node.line)
  if not lnum then
    return
  end

  local lines = vim.api.nvim_buf_get_lines(buf, lnum, lnum + 1, false)
  local text = node.icon .. ' ' .. node.name .. '   ' .. vim.trim(lines[1] or '')

  local list_items = {
    items = {
      {
        bufnr = self.code.buf,
        lnum = line,
        col = col,
        text = text,
      },
    },
    title = 'Outline',
  }

  utils.save_to_qf(list_items, is_loc, 'a')
  local open_qf_cmd = is_loc and 'lopen' or 'copen'

  local is_open, _ = utils.is_vim_list_open()
  if not is_open then
    vim.cmd(open_qf_cmd)
    vim.cmd('wincmd p')
  end
end

function Sidebar:_save_to_qf()
  local is_loc = false
  self:__add_to_qf(is_loc)
end

-- function Sidebar:_save_to_loc()
--   local is_loc = true
--   self:__add_to_qf(is_loc)
-- end

return Sidebar
