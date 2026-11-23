local Util = require('outline.pickers.utils')

local M = {}

function M.__filter_symbols(cfg_outline, contents, fn)
  vim.ui.select(contents, { prompt = 'Filter Symbols> ' }, function(choice)
    if not choice then
      return
    end
    local symbols = {}
    if choice ~= Util.all_kind then
      table.insert(symbols, Util.strip_whitespace(choice))
    end
    fn(symbols)
  end)
end

function M.__select_symbol(cfg_outline, contents, fn)
  vim.ui.select(contents, { prompt = 'Pick Symbol> ' }, function(choice)
    if not choice then
      return
    end
    fn(choice)
  end)
end

return M
