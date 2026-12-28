local M = {
  name = 'org',
}

local utils = require('outline.utils')

-- SymbolKind 15 = String
local KIND = 15

-- only needed by the backends that get the raw headline text
local TODO_WORDS = { TODO = true, DONE = true, NEXT = true, WAITING = true, CANCELLED = true }

-- org.nvim (xheisenbugx/org.nvim) ships its own parser, no treesitter involved
local function orgnvim_files()
  local ok, files = pcall(require, 'org.files')
  if ok and type(files) == 'table' and files.get_buffer then
    return files
  end
end

local function ts_parser(bufnr)
  local ok, parser = pcall(vim.treesitter.get_parser, bufnr, 'org')
  if ok then
    return parser
  end
end

-- tidy up a raw headline: drop the TODO word, priority and tags
local function clean_title(text)
  text = vim.trim(text)
  local word, rest = text:match('^(%S+)%s*(.*)$')
  if word and TODO_WORDS[word] then
    text = rest
  end
  text = text:gsub('^%[#%w+%]%s*', '')
  text = (' ' .. text):gsub('%s+:[%w_@#%%:\128-\255]+:%s*$', '')
  return vim.trim(text)
end

local function heading(level, title, row, raw)
  -- fall back to 0 when there's no title to point at
  local found = title ~= '' and raw:find(title, level + 1, true) or nil
  local col = found and found - 1 or 0
  return {
    level = level,
    title = title ~= '' and title or '(untitled)',
    row = row,
    col = col,
    end_col = col + #title,
  }
end

local function from_orgnvim(bufnr, files)
  local file = files.get_buffer(bufnr)
  local list = {}
  for _, h in ipairs(file.headlines) do
    -- inline tasks aren't real sections, leave them out!
    if not h.inlinetask then
      list[#list + 1] = heading(h.level, h.title or '', h.line - 1, h.raw)
    end
  end
  return list
end

local function from_treesitter(bufnr, parser)
  local query_str = [[
    (headline stars: (stars) @stars item: (item)? @name)
  ]]
  local parse_query = vim.treesitter.query.parse or vim.treesitter.query.parse_query
  local query = parse_query('org', query_str)
  local root = parser:parse()[1]:root()

  local list = {}
  for _, match in query:iter_matches(root, bufnr) do
    local nodes = {}
    for id, node in pairs(match) do
      -- nvim 0.11 hands back a list of nodes, older ones a single node
      nodes[query.captures[id]] = type(node) == 'table' and node[1] or node
    end

    if nodes.stars then
      local row = nodes.stars:range()
      local raw = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1] or ''
      local level = #(raw:match('^%*+') or '*')
      local text = nodes.name and vim.treesitter.get_node_text(nodes.name, bufnr) or ''
      list[#list + 1] = heading(level, clean_title(text), row, raw)
    end
  end
  return list
end

local function from_lines(bufnr)
  local list = {}
  for i, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
    local stars, text = line:match('^(%*+) (.*)$')
    if stars then
      list[#list + 1] = heading(#stars, clean_title(text), i - 1, line)
    end
  end
  return list
end

local function collect(bufnr)
  -- try the best parser first, fall through if it's missing or blows up
  local files = orgnvim_files()
  if files then
    local ok, list = pcall(from_orgnvim, bufnr, files)
    if ok then
      return list
    end
  end

  local parser = ts_parser(bufnr)
  if parser then
    local ok, list = pcall(from_treesitter, bufnr, parser)
    if ok then
      return list
    end
  end

  return from_lines(bufnr)
end

local function build_tree(headings, last_row)
  local root = {}
  local stack = {}

  local function close(end_row)
    local item = table.remove(stack)
    item.symbol.range['end'].line = end_row
  end

  for _, h in ipairs(headings) do
    while #stack > 0 and stack[#stack].level >= h.level do
      close(h.row - 1)
    end

    local symbol = {
      kind = KIND,
      name = h.title,
      selectionRange = {
        start = { line = h.row, character = h.col },
        ['end'] = { line = h.row, character = h.end_col },
      },
      range = {
        start = { line = h.row, character = 0 },
        ['end'] = { line = h.row, character = 0 },
      },
      children = {},
    }

    local parent = stack[#stack]
    table.insert(parent and parent.symbol.children or root, symbol)
    table.insert(stack, { level = h.level, symbol = symbol })
  end

  while #stack > 0 do
    close(last_row)
  end

  return root
end

---@param bufnr integer
---@param config table?
function M.supports_buffer(bufnr, config)
  local fts = config and config.filetypes or { 'org' }
  return vim.tbl_contains(fts, utils.buf_get_option(bufnr, 'ft'))
end

---@param callback fun(symbols?:outline.ProviderSymbol[], opts?:table)
---@param opts table
function M.request_symbols(callback, opts)
  local bufnr = vim.api.nvim_get_current_buf()
  local last_row = vim.api.nvim_buf_line_count(bufnr) - 1
  callback(build_tree(collect(bufnr), last_row), opts)
end

return M
