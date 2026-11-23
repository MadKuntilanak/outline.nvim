local util = require('outline.pickers.utils')
local M = {}

local function default_picker()
  return 'default'
end

local silent_warn_notify = false

---@param picker_name string?
local function get_picker(picker_name)
  picker_name = picker_name or ''

  if util.is_blank(picker_name) or silent_warn_notify then
    picker_name = default_picker()
  end

  local ok, picker = pcall(require, string.format('outline.pickers.%s', picker_name))

  if not ok then
    if not silent_warn_notify then
      vim.notify(
        string.format(
          'The picker `%s` has not been implemented yet.\nFalling back to the default `vim.ui.select`.',
          picker_name
        ),
        vim.log.levels.WARN
      )
      silent_warn_notify = true
    end
    return get_picker('default')
  end
  return picker
end

local function resolve_picker(cfg)
  local picker_name
  if cfg.o.picker and type(cfg.o.picker) == 'table' then
    picker_name = cfg.o.picker[1]
  else
    picker_name = cfg.o.picker
  end
  return get_picker(picker_name)
end

function M.filter_symbols(cfg_outline, kind_symbols, fn)
  local picker = resolve_picker(cfg_outline)
  if picker then
    picker.__filter_symbols(cfg_outline, kind_symbols, fn)
  end
end

function M.pick_symbol(cfg_outline, contents, fn)
  local picker = resolve_picker(cfg_outline)
  if picker then
    picker.__select_symbol(cfg_outline, contents, fn)
  end
end

return M
