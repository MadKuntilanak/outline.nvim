local Util = require('outline.pickers.utils')

local M = {}

local function format_title(str, icon, icon_hl)
  return {
    { ' ', 'FzfLuaTitle' },
    { (icon and icon .. ' ' or ''), icon_hl or 'FzfLuaTitle' },
    { str, 'FzfLuaTitle' },
    { ' ', 'FzfLuaTitle' },
  }
end

---@param contents string[]
local function get_width_and_height(contents)
  local max_height = 20
  local max_width = 50

  local height = #contents + 1
  local width = 0

  for _, symbol in pairs(contents) do
    width = math.max(width, vim.fn.strdisplaywidth(symbol))
  end

  local win_height = max_height < height and max_height or height
  local win_width = max_width > width and max_width or width

  return {
    win_height = win_height,
    win_width = win_width,
  }
end

function M.__filter_symbols(cfg_outline, contents, fn)
  local fzf = require('fzf-lua')

  local win_opts = get_width_and_height(contents)
  local pad_entry = 3

  local entry_str = {}
  for _, symbol in pairs(contents) do
    if symbol ~= Util.all_kind then
      local kind = cfg_outline.o.symbols.icons
      if kind[symbol] then
        local icon = kind[symbol].icon
        local icon_hl = fzf.utils.ansi_from_hl(kind[symbol].hl, icon)
        local icon_width = vim.fn.strdisplaywidth(icon)

        local padding = pad_entry - icon_width
        local pad_str = string.rep(' ', padding)

        table.insert(entry_str, icon_hl .. pad_str .. symbol)
      end
    else
      table.insert(entry_str, string.format('%-2s %s', '', symbol))
    end
  end

  local actions = {
    ['default'] = {
      fn = function(selected, _)
        if not selected or #selected == 0 then
          return
        end

        local symbols = {}

        for _, sel in ipairs(selected) do
          local str_e = fzf.utils.strip_ansi_coloring(sel)
          str_e = Util.strip_whitespace(str_e)
          if str_e ~= Util.all_kind then
            local symbol_name = str_e:match('[a-zA-Z].*$')
            if symbol_name then
              table.insert(symbols, symbol_name)
            end
          end
        end

        fn(symbols)
      end,
    },
  }
  local fzf_opts = { ['--multi'] = true }

  fzf.fzf_exec(entry_str, {
    winopts = vim.tbl_deep_extend('force', {
      title = format_title('Filter Symbol'),
      title_pos = 'center',
      width = win_opts.win_width,
      height = win_opts.win_height,
      col = 0.50,
      row = 0.50,
    }, cfg_outline.o.picker_config.fzflua.winopts or {}),
    actions = actions,
    fzf_opts = fzf_opts,
  })
end

function M.__select_symbol(cfg_outline, contents, fn)
  local fzf = require('fzf-lua')
  local selected

  local actions = {
    ['default'] = {
      fn = function(selection)
        selected = selection and selection[1]
        fn(selected)
      end,
    },
  }
  fzf.fzf_exec(contents, {
    winopts = vim.tbl_deep_extend('force', {
      title = format_title('Pick Symbol'),
      title_pos = 'center',
    }, cfg_outline.o.picker_config.fzflua.winopts or {}),
    actions = actions,
  })
end

return M
