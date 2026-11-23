--- file: outline/init.lua
local Sidebar = require('outline.sidebar')
local cfg = require('outline.config')
local highlight = require('outline.highlight')
local providers = require('outline.providers.init')
local symbols = require('outline.symbols')
local utils = require('outline.utils')

local M = {
  ---@type table<integer, outline.Sidebar> key = handle tabpage
  sidebars = {},
  ---@type table<string, outline.Sidebar> key = 'float_<handle tabpage>'
  float_sidebars = {},
  ---@type outline.Sidebar
  current = nil,
}

local function tab_sidebars()
  local tab = vim.api.nvim_get_current_tabpage()
  local list = {}
  for _, s in ipairs({ M.sidebars[tab] or false, M.float_sidebars['float_' .. tab] or false }) do
    if s then
      list[#list + 1] = s
    end
  end
  return list
end

local function code_win_hint()
  for _, s in ipairs(tab_sidebars()) do
    if s:has_code_win() then
      return s.code.win
    end
  end
end

local function each_sidebar(method, args)
  for _, s in ipairs(tab_sidebars()) do
    if s.view then
      s[method](s, unpack(args or {}))
    end
  end
end

local function setup_global_autocmd()
  if utils.table_has_content(cfg.o.outline_items.auto_update_events.items) then
    vim.api.nvim_create_autocmd(cfg.o.outline_items.auto_update_events.items, {
      pattern = '*',
      callback = function()
        -- M._sidebar_do('_refresh')
        each_sidebar('_refresh')
      end,
    })
  end
  vim.api.nvim_create_autocmd('WinEnter', {
    pattern = '*',
    callback = function()
      local s = M._get_sidebar()
      local w = vim.api.nvim_get_current_win()
      if s and s.preview then
        -- Don't close preview when entering preview!
        if not s.preview.win or s.preview.win ~= w then
          s.preview:close()
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd('TabClosed', {
    pattern = '*',
    -- callback = function(o)
    --   local tab = tonumber(o.file)
    --   if not tab then
    --     return
    --   end
    --
    --   local s = M.sidebars[tab]
    --   if s then
    --     s:destroy()
    --     M.sidebars[tab] = nil
    --   end
    --
    --   local float_key = 'float_' .. tostring(tab)
    --   local s_float = M.float_sidebars[float_key]
    --   if s_float then
    --     s_float:destroy()
    --     M.float_sidebars[float_key] = nil
    --   end
    -- end,
    callback = function()
      for key, s in pairs(M.sidebars) do
        if not vim.api.nvim_tabpage_is_valid(key) then
          s:destroy()
          M.sidebars[key] = nil
        end
      end
      for key, s in pairs(M.float_sidebars) do
        local tab = tonumber(key:match('float_(%d+)'))
        if not (tab and vim.api.nvim_tabpage_is_valid(tab)) then
          s:destroy()
          M.float_sidebars[key] = nil
        end
      end
    end,
  })
end

---Obtain the sidebar object for current tabpage
---@param set_current? boolean Set to false to disable setting M.current
---@return outline.Sidebar|nil
function M._get_sidebar(set_current)
  local tab = vim.api.nvim_get_current_tabpage()
  local float_key = 'float_' .. tostring(tab)

  -- Prefer the floating outline if it is currently open.
  local float_sidebar = M.float_sidebars[float_key]
  local sidebar = M.sidebars[tab]

  local result
  if float_sidebar and float_sidebar.view:is_open() then
    result = float_sidebar
  else
    result = sidebar
  end

  if set_current ~= false then
    M.current = result
  end

  return result
end

---Run a Sidebar method by getting the sidebar of current tabpage, with args.
---NOP if sidebar not found for this tabpage.
---@param method string Must be valid
---@param args? table
---@return any return_of_method Depends on sidebar `method`
function M._sidebar_do(method, args)
  local sidebar = M._get_sidebar()
  if not sidebar then
    return
  end

  args = args or {}
  return sidebar[method](sidebar, unpack(args))
end

function M.close_outline()
  return M._sidebar_do('close')
end

M.close = M.close_outline

---Toggle the outline window, and return whether the outline window is open
---after this operation.
---@param opts? outline.OutlineOpts Table of options
---@return boolean is_open Whether outline window is now open
function M.toggle_outline(opts)
  opts = opts or { focus_outline = true }
  opts.code_win = opts.code_win or code_win_hint()
  local sidebar = M._get_sidebar()
  if not sidebar then
    M.open_outline(opts)
    return true
  end
  return sidebar:toggle(opts)
end

M.toggle = M.toggle_outline

---Set cursor to focus on the outline window, return whether the window is
---currently open.
---@return boolean is_open Whether the window is open
function M.focus_outline()
  return M._sidebar_do('focus')
end

---Set cursor to focus on the code window, return whether this operation was successful.
---@return boolean ok Whether it was successful. If unsuccessful, it might mean that the attached code window has been closed or is no longer valid.
function M.focus_code()
  return M._sidebar_do('focus_code')
end

---Toggle focus between outline and code window, returns whether it was successful.
---@return boolean ok Whether it was successful. If `ok=false`, either the outline window is not open or the code window is no longer valid.
function M.focus_toggle()
  return M._sidebar_do('focus_toggle')
end

---Set position of outline window to match cursor position in code, return
---whether the window is just newly opened (previously not open).
---@param opts? outline.OutlineOpts Field `focus_outline` = `false` or `nil` means don't focus on outline window after following cursor. If opts is not provided, focus will be on outline window after following cursor.
---@return boolean ok Whether it was successful. If ok=false, either the outline window is not open or the code window cannot be found.
function M.follow_cursor(opts)
  return M._sidebar_do('follow_cursor', { opts })
end

---Trigger re-requesting of symbols from provider (forced, bypasses all guards)
function M.refresh_outline()
  return M._sidebar_do('_refresh', { true })
end

M.refresh = M.refresh_outline

---Freeze the outline: stop following/watching buffer changes.
---While frozen, switching buffers will not update the outline.
---Call again (or OutlineUnfreeze) to resume normal behaviour.
function M.freeze_outline()
  return M._sidebar_do('_freeze')
end

---Unfreeze the outline: resume normal follow/watch behaviour.
function M.unfreeze_outline()
  return M._sidebar_do('_thaw')
end

---Toggle freeze state of the outline.
---@return boolean|nil frozen Whether the outline is now frozen, or nil if no outline open.
function M.toggle_freeze_outline()
  return M._sidebar_do('_toggle_freeze')
end

M.freeze = M.freeze_outline
M.unfreeze = M.unfreeze_outline
M.toggle_freeze = M.toggle_freeze_outline

function M.open_float(opts)
  opts = opts or {}
  opts.code_win = opts.code_win or code_win_hint()
  opts.float_win = true
  opts.focus_outline = true

  local tab = vim.api.nvim_get_current_tabpage()
  local float_key = 'float_' .. tostring(tab)
  local float_sidebar = M.float_sidebars[float_key]

  if float_sidebar and float_sidebar.view:is_open() then
    float_sidebar:close()
    float_sidebar:destroy()
    M.float_sidebars[float_key] = nil
    M.current = M.sidebars[tab]
    return
  end

  if not float_sidebar then
    float_sidebar = Sidebar:new(float_key)
    M.float_sidebars[float_key] = float_sidebar
  end
  M.current = float_sidebar

  return float_sidebar:open(opts)
end

M.float = M.open_float

---Open the outline window.
---@param opts? outline.OutlineOpts Field focus_outline=false means don't focus on outline window after opening. If opts is not provided, focus will be on outline window after opening.
function M.open_outline(opts)
  opts = opts or { focus_outline = true }
  opts.code_win = opts.code_win or code_win_hint()

  local tab = vim.api.nvim_get_current_tabpage()
  local sidebar = M.sidebars[tab]

  if not sidebar then
    sidebar = Sidebar:new(tab)
    M.sidebars[tab] = sidebar
  end

  M.current = sidebar

  return sidebar:open(opts)
end

M.open = M.open_outline

---@return boolean? has_focus Nil when no outline opened yet, otherwise returns whether cursor is in outline window.
function M.is_focus_in_outline()
  return M._sidebar_do('has_focus')
end

M.has_focus = M.is_focus_in_outline

---@return boolean
function M.is_open()
  local sidebar = M._get_sidebar()
  if sidebar then
    return sidebar.view:is_open()
  end
  return false
end

---@param sidebar outline.Sidebar
---@param opts outline.BreadcrumbOpts
---@return string
local function _get_breadcrumb(sidebar, opts)
  local list = sidebar.hovered
  -- TODO: Use cursor column in sidebar:build_outline to prevent
  -- siblings being included
  local names = {}
  for _, node in ipairs(list) do
    if node.depth > opts.depth then
      break
    end
    names[node.depth] = node.name
  end

  return table.concat(names, opts.sep)
end

---@param opts? outline.BreadcrumbOpts
---@return string|nil breadcrumb nil if outline not open
function M.get_breadcrumb(opts)
  local sidebar = M._get_sidebar()

  if not sidebar then
    return
  end

  opts = opts or {}
  opts.sep = opts.sep or ' > '
  if not opts.depth or opts.depth < 1 then
    opts.depth = math.huge
  end

  return _get_breadcrumb(sidebar, opts)
end

---@param opts outline.SymbolOpts
---@return string|nil
function M.get_symbol(opts)
  local sidebar = M._get_sidebar()
  if not sidebar then
    return
  end

  opts = opts or {}
  local depth = opts.depth
  if not opts.depth or opts.depth < 1 then
    depth = math.huge
  end

  if not utils.table_has_content(sidebar.hovered) then
    return ''
  end

  local kind
  if opts.kind then
    kind = require('outline.symbols').str_to_kind[opts.kind]
  end

  for i = #sidebar.hovered, 1, -1 do
    local node = sidebar.hovered[i]
    if node.depth <= depth and (not kind or node.kind == kind) then
      return node.name
    end
  end
  return ''
end

---Handle follow cursor command with bang
local function _cmd_follow_cursor(opts)
  M.follow_cursor({ focus_outline = not opts.bang })
end

---Handle open/toggle command with mods and bang
local function _cmd_open_with_mods(fn)
  return function(opts)
    local fnopts = { focus_outline = not opts.bang }
    if _G._outline_nvim_has[8] then
      local sc = opts.smods.split
      if sc ~= '' then
        fnopts.split_command = sc .. ' vsplit'
      end
    end

    fn(fnopts)
  end
end

---Open a floating window displaying debug information about outline
function M.show_status()
  local sidebar = M._get_sidebar()
  local buf, win = 0, 0
  local is_open, provider, provider_info

  if sidebar then
    buf = sidebar.code.buf
    win = sidebar.code.win
    is_open = sidebar.view:is_open()
    provider = sidebar.provider
    provider_info = sidebar.provider_info
  end

  if not is_open then
    provider, provider_info = providers.find_provider()
  end

  ---@type outline.StatusContext
  local ctx = {
    priority = cfg.o.providers.priority,
    outline_open = is_open,
    provider = provider,
    provider_info = provider_info,
  }

  if buf and vim.api.nvim_buf_is_valid(buf) then
    ctx.ft = utils.buf_get_option(buf, 'ft')
    ctx.filter = cfg.o.symbols.user_config_filter[ctx.ft]
    -- 'else' is handled in help.lua
  end

  ctx.default_filter = cfg.o.symbols.user_config_filter.default

  if provider ~= nil then
    -- Just show code window is active when the first outline in this tabpage
    -- has not yet been opened.
    if not sidebar then
      ctx.code_win_active = true
    else
      ctx.code_win_active = sidebar:has_code_win()
    end
  end

  return require('outline.help').show_status(ctx)
end

function M.has_provider()
  return providers.has_provider()
end

local function setup_commands()
  local cmd = function(n, c, o)
    vim.api.nvim_create_user_command('Outline' .. n, c, o)
  end

  cmd('', _cmd_open_with_mods(M.toggle_outline), {
    desc = 'Toggle the outline window. \
With bang, keep focus on initial window after opening.',
    nargs = 0,
    bang = true,
  })
  cmd('Open', _cmd_open_with_mods(M.open_outline), {
    desc = 'With bang, keep focus on initial window after opening.',
    nargs = 0,
    bang = true,
  })
  cmd('Close', M.close_outline, { nargs = 0 })
  cmd('FocusOutline', M.focus_outline, { nargs = 0 })
  cmd('FocusCode', M.focus_code, { nargs = 0 })
  cmd('Focus', M.focus_toggle, { nargs = 0 })
  cmd('Status', M.show_status, {
    desc = 'Show a message about the current status of the outline window.',
    nargs = 0,
  })
  cmd('Follow', _cmd_follow_cursor, {
    desc = "Update position of outline with position of cursor. \
With bang, don't switch cursor focus to outline window.",
    nargs = 0,
    bang = true,
  })
  cmd('Float', M.open_float, {
    desc = 'Open outline in a floating window.',
    nargs = 0,
  })
  cmd('Refresh', M.refresh_outline, {
    desc = 'Trigger manual outline refresh of items.',
    nargs = 0,
  })
  cmd('Freeze', M.freeze_outline, {
    desc = 'Freeze the outline on the current buffer. Buffer switches will not update the outline.',
    nargs = 0,
  })
  cmd('Unfreeze', M.unfreeze_outline, {
    desc = 'Unfreeze the outline and resume normal follow/watch behaviour.',
    nargs = 0,
  })
  cmd('ToggleFreeze', M.toggle_freeze_outline, {
    desc = 'Toggle frozen state of the outline.',
    nargs = 0,
  })
end

---Set up configuration options for outline.
---@param opts? outline.SetupOpts
function M.setup(opts)
  local minor = vim.version().minor

  if minor < 7 then
    vim.notify('outline.nvim requires nvim-0.7 or higher!', vim.log.levels.ERROR)
    return
  end

  _G._outline_nvim_has = {
    [8] = minor >= 8,
    [9] = minor >= 9,
    [10] = minor >= 10,
    [11] = minor >= 11,
  }

  cfg.setup(opts)
  highlight.setup()
  symbols.setup()

  setup_global_autocmd()
  setup_commands()
end

return M
