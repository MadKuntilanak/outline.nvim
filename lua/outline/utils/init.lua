local M = {}

---maps the table|string of keys to the action
---@param keys table
---@param action function|string
function M.nmap(bufnr, keys, action)
  for _, lhs in ipairs(keys) do
    vim.keymap.set('n', lhs, action, { silent = true, noremap = true, buffer = bufnr })
  end
end

--- @param  f function
--- @param  delay number
--- @return function
function M.debounce(f, delay)
  local timer = vim.loop.new_timer()

  return function(...)
    local args = { ... }

    timer:start(
      delay,
      0,
      vim.schedule_wrap(function()
        timer:stop()
        f(unpack(args))
      end)
    )
  end
end

---@param winnr integer
---@param lnum integer 1-based line number
---@param durationMs number|boolean
---@param hl_group? string highlight group for the whole line
---@param node_range? {start_col: integer, end_col: integer} column range for symbol highlight
---@param node_hl_group? string highlight group for the symbol range (default: 'CurSearch')
function M.flash_highlight(winnr, lnum, durationMs, hl_group, node_range, node_hl_group)
  if durationMs == false then
    return
  end

  hl_group = hl_group or 'Visual'

  if durationMs == true or durationMs == 1 then
    durationMs = 400
  end

  -- Highlight the whole line.
  local matchid = vim.fn.matchaddpos(hl_group, { { lnum } }, 10, -1, { window = winnr })

  -- Optionally highlight a specific column range within the line (e.g. symbol name).
  local node_matchid
  if node_range then
    node_hl_group = node_hl_group or 'CurSearch'
    -- matchaddpos col range: {lnum, col, length} — cols are 1-based.
    node_matchid = vim.fn.matchaddpos(
      node_hl_group,
      { { lnum, node_range.start_col + 1, node_range.end_col - node_range.start_col } },
      11, -- higher priority than line hl
      -1,
      { window = winnr }
    )
  end

  local _durationMs = tonumber(durationMs)
  if not _durationMs then
    return
  end

  vim.defer_fn(function()
    pcall(vim.fn.matchdelete, matchid, winnr)
    if node_matchid then
      pcall(vim.fn.matchdelete, node_matchid, winnr)
    end
  end, _durationMs)
end

---@param module string   Used as message if second param omitted
---@param message? string
---@param loglevel?number
function M.echo(module, message, loglevel)
  loglevel = loglevel or 1

  if not message then
    message = module
    module = ''
  end
  local prefix = 'outline'
  if module ~= '' then
    prefix = prefix .. '.' .. module
  end

  local _log = {
    ['1'] = vim.log.levels.INFO,
    ['2'] = vim.log.levels.WARN,
    ['3'] = vim.log.levels.ERROR,
  }

  -- local prefix_chunk = { '(' .. prefix .. ') ', 'WarningMsg' }
  -- For now we don't echo much, so add all to history
  -- vim.api.nvim_echo({ prefix_chunk, { message } }, true, {})
  vim.notify(message, _log[loglevel], { title = prefix })
end

---@param t? table
function M.table_has_content(t)
  return t and next(t) ~= nil
end

---@param t? table|string
function M.str_or_nonempty_table(t)
  return type(t) == 'string' or M.table_has_content(t)
end

function M.table_to_str(t)
  local ret = ''
  for _, value in ipairs(t) do
    ret = ret .. tostring(value)
  end
  return ret
end

function M.str_to_table(str)
  local t = {}
  for i = 1, #str do
    t[i] = str:sub(i, i)
  end
  return t
end

---@return string[]|nil
function M.get_contents_symbols(opts)
  if not opts.o.symbols.icons then
    vim.notify('simbols.icons not found!', vim.log.levels.ERROR)
    return
  end

  local symbols_items = {}

  for key, _ in pairs(opts.o.symbols.icons) do
    symbols_items[#symbols_items + 1] = key
  end

  symbols_items[#symbols_items + 1] = M.all_kind or 'All'
  table.sort(symbols_items)

  return symbols_items
end

--- Copies an array and returns it because lua usually does references
---@generic T
---@param t T[]
---@return T[]
function M.array_copy(t)
  local ret = {}
  for _, value in ipairs(t) do
    table.insert(ret, value)
  end
  return ret
end

--- Deep copy a table, deeply excluding certain keys
function M.deepcopy_excluding(t, keys)
  local res = {}

  for key, value in pairs(t) do
    if not vim.tbl_contains(keys, key) then
      if type(value) == 'table' then
        res[key] = M.deepcopy_excluding(value, keys)
      else
        res[key] = value
      end
    end
  end

  return res
end

--- Get option value of given buffer.
--- @param bufnr integer
--- @param name string
--- @return any
function M.buf_get_option(bufnr, name)
  if _G._outline_nvim_has[10] then
    return vim.api.nvim_get_option_value(name, { buf = bufnr })
  else
    ---@diagnostic disable-next-line:deprecated
    return vim.api.nvim_buf_get_option(bufnr, name)
  end
end

--- Set option value of given buffer.
--- @param bufnr integer
--- @param name string
function M.buf_set_option(bufnr, name, value)
  if _G._outline_nvim_has[10] then
    return vim.api.nvim_set_option_value(name, value, { buf = bufnr })
  else
    ---@diagnostic disable-next-line:deprecated
    return vim.api.nvim_buf_set_option(bufnr, name, value)
  end
end

--- Get option value of given window.
--- @param winnr integer
--- @param name string
--- @return any
function M.win_get_option(winnr, name)
  if _G._outline_nvim_has[10] then
    return vim.api.nvim_get_option_value(name, { win = winnr })
  else
    ---@diagnostic disable-next-line:deprecated
    return vim.api.nvim_buf_get_option(winnr, name)
  end
end

--- Set option value of given window.
--- @param winnr integer
--- @param name string
function M.win_set_option(winnr, name, value)
  if _G._outline_nvim_has[10] then
    return vim.api.nvim_set_option_value(name, value, { win = winnr })
  else
    ---@diagnostic disable-next-line:deprecated
    return vim.api.nvim_win_set_option(winnr, name, value)
  end
end

function M.render_centered_text(bufnr, text)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if type(text) == 'string' then
    text = { text }
  end
  local winid
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(win) == bufnr then
      winid = win
      break
    end
  end
  local height = 40
  local width = 30
  if winid then
    height = vim.api.nvim_win_get_height(winid)
    width = vim.api.nvim_win_get_width(winid)
  end
  local lines = {}
  for _ = 1, (height / 2) - (#text / 2) do
    table.insert(lines, '')
  end
  local all_sublines = {}
  for _, line in ipairs(text) do
    for _, subline in ipairs(vim.split(line, '\n', { plain = true })) do
      table.insert(all_sublines, subline)
    end
  end

  local max_width = 0
  for _, subline in ipairs(all_sublines) do
    max_width = math.max(max_width, vim.api.nvim_strwidth(subline))
  end
  local left = string.rep(' ', (width - max_width) / 2)

  for _, subline in ipairs(all_sublines) do
    table.insert(lines, left .. subline)
  end
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].modifiable = false
end

function M.render_filter_text(cfg)
  local filter_text = {}
  for i, _ in pairs(cfg.o.symbols.filter.default) do
    if cfg.o.symbols.filter.default[i] == true then
      table.insert(filter_text, i)
    end
  end
  return filter_text
end

---@param win integer
---@param line integer
---@param col integer
function M.set_cursor_safe(win, line, col)
  local buf = vim.api.nvim_win_get_buf(win)
  local line_count = vim.api.nvim_buf_line_count(buf)
  local safe_line = math.min(math.max(line + 1, 1), line_count)
  vim.api.nvim_win_set_cursor(win, { safe_line, col })
end

local results = {
  quickfix = {
    title = '',
    items = {},
  },
  location = {
    title = '',
    items = {},
  },
}

---@param list_items table
---@return  {items: table, title:string}
local build_qf_opts = function(list_items)
  local opts = {
    items = list_items.items,
    title = list_items.title,
  }

  local data_context = list_items.context
  if type(data_context) == 'table' then
    opts.context = vim.deepcopy(data_context)
  else
    opts.context = list_items.context
  end
  return opts
end

---@param buf? integer
function M.is_loclist(buf)
  buf = buf or 0
  return vim.fn.getloclist(buf, { filewinid = 1 }).filewinid ~= 0
end

function M.is_vim_list_open()
  local curbuf = vim.api.nvim_get_current_buf()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local buf = vim.api.nvim_win_get_buf(win)
    if curbuf == buf then
      if M.is_loclist(win) then
        return true, 'loclist'
      end
      if vim.bo[buf].filetype == 'qf' then
        return true, 'quickfix'
      end
    end
  end
  return false, 'none'
end

---@param list_items table
---@param is_loc? boolean
---@param winid? integer
---@param mode? string
function M.save_to_qf(list_items, is_loc, mode, winid)
  is_loc = is_loc or false
  mode = mode or ' '

  local opts = build_qf_opts(list_items)

  if not is_loc then
    vim.fn.setqflist({}, mode, opts)
    return
  end

  winid = winid or vim.api.nvim_get_current_win()
  vim.fn.setloclist(winid, {}, mode, opts)
end

return M
