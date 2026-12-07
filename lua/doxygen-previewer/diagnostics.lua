local log = require("doxygen-previewer.log")
local util = require("doxygen-previewer.util")

local M = {}

M.namespace = vim.api.nvim_create_namespace("doxygen-previewer")

--- @class DoxygenDiagnosticItem
--- @field filename string
--- @field lnum integer 1-based line number
--- @field col integer 1-based column number
--- @field severity integer vim.diagnostic.severity
--- @field message string
--- @field type string "E"|"W"|"I"

--- @type DoxygenDiagnosticItem[]
local last_items = {}

--- @type table<integer, boolean>
local active_bufs = {}

--- Parse doxygen stderr output (`WARN_FORMAT = "$file:$line: $text"`)
--- @param stderr? string
--- @param opts? { cwd?: string, shadow_map?: table<string, string> }
--- @return DoxygenDiagnosticItem[]
function M.parse(stderr, opts)
  opts = opts or {}
  if not stderr or stderr == "" then
    return {}
  end

  local cwd = opts.cwd
  local shadow_map = opts.shadow_map or {}
  local items = {} --- @type DoxygenDiagnosticItem[]

  for line in stderr:gmatch("[^\r\n]+") do
    -- Support both Windows drive letter paths (C:\foo:12: msg) and POSIX paths (/foo:12: msg)
    local file, lnum_str, text = line:match("^([A-Za-z]:[^:]+):(%d+):%s*(.+)$")
    if not file then
      file, lnum_str, text = line:match("^([^:]+):(%d+):%s*(.+)$")
    end

    if file and lnum_str and text then
      local norm_file = util.normalize_path(vim.trim(file))
      if shadow_map[norm_file] then
        norm_file = shadow_map[norm_file]
      elseif cwd and not norm_file:match("^/") and not norm_file:match("^[A-Za-z]:/") then
        norm_file = util.normalize_path(vim.fs.joinpath(cwd, norm_file))
      end

      local lnum = tonumber(lnum_str) or 1
      if lnum < 1 then
        lnum = 1
      end

      local lower = text:lower()
      local severity = vim.diagnostic.severity.WARN
      local qf_type = "W"
      if lower:match("^error:") or lower:find("error:", 1, true) then
        severity = vim.diagnostic.severity.ERROR
        qf_type = "E"
      elseif lower:match("^warning:") or lower:find("warning:", 1, true) then
        severity = vim.diagnostic.severity.WARN
        qf_type = "W"
      elseif lower:match("^notice:") or lower:match("^info:") then
        severity = vim.diagnostic.severity.INFO
        qf_type = "I"
      end

      table.insert(items, {
        filename = norm_file,
        lnum = lnum,
        col = 1,
        severity = severity,
        message = vim.trim(text),
        type = qf_type,
      })
    elseif #items > 0 and line:match("^%s+%S") then
      -- Continuation line of previous diagnostic
      local prev = items[#items]
      prev.message = prev.message .. " " .. vim.trim(line)
    end
  end

  return items
end

--- Resolve loaded buffer number for a normalized file path
--- @param filename string
--- @param fallback_bufnr? integer
--- @return integer?
local function find_bufnr_for_file(filename, fallback_bufnr)
  local norm_target = util.normalize_path(filename)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      local bname = util.normalize_path(vim.api.nvim_buf_get_name(bufnr))
      if bname == norm_target then
        return bufnr
      end
    end
  end
  if fallback_bufnr and vim.api.nvim_buf_is_valid(fallback_bufnr) then
    local fb_name = util.normalize_path(vim.api.nvim_buf_get_name(fallback_bufnr))
    if fb_name == norm_target or vim.fn.fnamemodify(fb_name, ":t") == vim.fn.fnamemodify(norm_target, ":t") then
      return fallback_bufnr
    end
  end
  return nil
end

--- Apply parsed stderr diagnostics to vim.diagnostic and optionally quickfix
--- @param stderr? string
--- @param opts DoxygenPreviewerOptions
--- @param ctx? { bufnr?: integer, cwd?: string, shadow_map?: table<string, string> }
--- @return DoxygenDiagnosticItem[]
function M.publish(stderr, opts, ctx)
  ctx = ctx or {}
  if stderr and stderr ~= "" then
    log.debug("doxygen stderr:\n%s", stderr)
  end

  local items = M.parse(stderr, {
    cwd = ctx.cwd,
    shadow_map = ctx.shadow_map,
  })
  last_items = items

  local diag_opts = (opts and opts.diagnostics) or { enabled = true, quickfix = false }

  if diag_opts.enabled ~= false then
    --- @type table<integer, vim.Diagnostic[]>
    local by_buf = {}
    for _, item in ipairs(items) do
      local bufnr = find_bufnr_for_file(item.filename, ctx.bufnr)
      if bufnr then
        by_buf[bufnr] = by_buf[bufnr] or {}
        table.insert(by_buf[bufnr], {
          lnum = math.max(0, item.lnum - 1),
          col = math.max(0, item.col - 1),
          severity = item.severity,
          message = item.message,
          source = "doxygen",
        })
      end
    end

    -- Clear previously annotated buffers that now have no diagnostics
    for bufnr, _ in pairs(active_bufs) do
      if not by_buf[bufnr] then
        if vim.api.nvim_buf_is_valid(bufnr) then
          vim.diagnostic.set(M.namespace, bufnr, {})
        end
        active_bufs[bufnr] = nil
      end
    end

    for bufnr, diags in pairs(by_buf) do
      vim.diagnostic.set(M.namespace, bufnr, diags)
      active_bufs[bufnr] = true
    end
  end

  if diag_opts.quickfix then
    M.set_quickfix(items, false)
  end

  return items
end

--- Populate quickfix list with diagnostic items
--- @param items DoxygenDiagnosticItem[]
--- @param open_window boolean
function M.set_quickfix(items, open_window)
  local qf_items = {}
  for _, item in ipairs(items) do
    table.insert(qf_items, {
      filename = item.filename,
      lnum = item.lnum,
      col = item.col,
      text = item.message,
      type = item.type,
    })
  end
  vim.fn.setqflist({}, "r", {
    title = "Doxygen",
    items = qf_items,
  })
  if open_window and #qf_items > 0 then
    vim.cmd("copen")
  end
end

--- Open latest Doxygen warnings/errors in quickfix list
function M.open_quickfix()
  M.set_quickfix(last_items, true)
  if #last_items == 0 then
    log.info("No Doxygen diagnostics.")
  end
end

--- Get latest diagnostic items
--- @return DoxygenDiagnosticItem[]
function M.get_items()
  return last_items
end

--- Clear all diagnostics and stored items
function M.clear()
  for bufnr, _ in pairs(active_bufs) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      vim.diagnostic.set(M.namespace, bufnr, {})
    end
  end
  active_bufs = {}
  last_items = {}
end

return M

-- vim:ts=2:sts=2:sw=2:et:
