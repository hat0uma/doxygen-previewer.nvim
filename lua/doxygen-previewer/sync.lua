local doxygen = require("doxygen-previewer.doxygen")
local prelive = require("prelive")

local M = {}

local last_sent = {
  path = nil,
  anchor = nil,
}

--- Extract symbol name near cursor using Treesitter if available, falling back to <cword>
--- @param bufnr integer
--- @return string?
function M.get_cursor_symbol(bufnr)
  -- Try Treesitter node traversal safely
  if vim.treesitter and type(vim.treesitter.get_node) == "function" then
    local ok, node = pcall(vim.treesitter.get_node, { bufnr = bufnr })
    if ok and node then
      local cur = node
      local max_depth = 8
      while cur and max_depth > 0 do
        local ntype = cur:type()
        if
          ntype == "function_definition"
          or ntype == "function_declarator"
          or ntype == "declaration"
          or ntype == "class_specifier"
          or ntype == "struct_specifier"
          or ntype == "namespace_definition"
          or ntype == "method_declaration"
        then
          local name_nodes = cur:field("name")
          if name_nodes and name_nodes[1] then
            local tok_ok, text = pcall(vim.treesitter.get_node_text, name_nodes[1], bufnr)
            if tok_ok and text and text ~= "" then
              return vim.trim(text)
            end
          end
        end
        cur = cur:parent()
        max_depth = max_depth - 1
      end
    end
  end

  -- Fallback to word under cursor
  local ok, cword = pcall(vim.fn.expand, "<cword>")
  if ok and type(cword) == "string" and cword ~= "" then
    return cword
  end
  return nil
end

--- Broadcast navigation or anchor update to prelive if supported
--- @param serve_key string
--- @param html_file string?
--- @param anchor string?
--- @return boolean sent
function M.broadcast(serve_key, html_file, anchor)
  if type(prelive.broadcast) ~= "function" then
    return false
  end
  if not serve_key or serve_key == "" or not html_file or html_file == "" then
    return false
  end

  if last_sent.path == html_file and last_sent.anchor == anchor then
    return false
  end

  local event
  local payload
  if last_sent.path == html_file and anchor and anchor ~= "" then
    event = "anchor"
    payload = { anchor = anchor }
  else
    event = "navigate"
    payload = { path = html_file, anchor = anchor }
  end

  local ok = prelive.broadcast(serve_key, event, payload)
  if ok == false then
    return false
  end

  last_sent.path = html_file
  last_sent.anchor = anchor
  return true
end

--- Synchronize preview with cursor symbol (CursorHold)
--- @param ctx { serve_key?: string, serve_dir?: string, bufnr: integer, tag_index?: DoxygenTagIndex }
--- @return boolean
function M.sync_cursor(ctx)
  local key = ctx and (ctx.serve_key or ctx.serve_dir) or nil
  if not key or not ctx.bufnr or not vim.api.nvim_buf_is_valid(ctx.bufnr) then
    return false
  end
  local filepath = vim.api.nvim_buf_get_name(ctx.bufnr)
  local symbol = M.get_cursor_symbol(ctx.bufnr)
  local html_file, anchor = doxygen.resolve_tag_target(ctx.tag_index, symbol, filepath)
  if not html_file then
    html_file = doxygen.resolve_html_name(ctx.bufnr, ctx.tag_index)
  end
  return M.broadcast(key, html_file, anchor)
end

--- Synchronize preview with active buffer (BufEnter)
--- @param ctx { serve_key?: string, serve_dir?: string, bufnr: integer, tag_index?: DoxygenTagIndex }
--- @return boolean
function M.sync_buffer(ctx)
  local key = ctx and (ctx.serve_key or ctx.serve_dir) or nil
  if not key or not ctx.bufnr or not vim.api.nvim_buf_is_valid(ctx.bufnr) then
    return false
  end
  local filepath = vim.api.nvim_buf_get_name(ctx.bufnr)
  local html_file, anchor = doxygen.resolve_tag_target(ctx.tag_index, nil, filepath)
  if not html_file then
    html_file = doxygen.resolve_html_name(ctx.bufnr, ctx.tag_index)
  end
  return M.broadcast(key, html_file, anchor)
end

--- Record currently displayed html page (e.g. after prelive.go)
--- @param html_file string?
function M.set_current(html_file)
  last_sent.path = html_file
  last_sent.anchor = nil
end

--- Reset sync state
function M.reset()
  last_sent.path = nil
  last_sent.anchor = nil
end

return M

-- vim:ts=2:sts=2:sw=2:et:
