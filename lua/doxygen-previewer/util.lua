local M = {}

local log = require("doxygen-previewer.log")

--- Check whether running on Windows
--- @return boolean
function M.is_windows()
  return vim.fn.has("win32") == 1 or vim.fn.has("win64") == 1
end

--- Normalize path separators to forward slashes (for consistent comparison/Doxyfile)
--- @param path string
--- @return string
function M.normalize_path(path)
  if not path then
    return ""
  end
  local normalized = path:gsub("\\", "/")
  normalized = normalized:gsub("/+$", "")
  if normalized == "" and path:sub(1, 1) == "/" then
    return "/"
  end
  return normalized
end

--- Check if a path exists as a regular file
--- @param path string
--- @return boolean
function M.is_file(path)
  if not path or path == "" then
    return false
  end
  local stat = vim.uv.fs_stat(path)
  return stat ~= nil and stat.type == "file"
end

--- Check if a path exists as a directory
--- @param path string
--- @return boolean
function M.is_dir(path)
  if not path or path == "" then
    return false
  end
  local stat = vim.uv.fs_stat(path)
  return stat ~= nil and stat.type == "directory"
end

--- Ensure directory exists recursively
--- @param path string
--- @return boolean ok
--- @return string? err
function M.ensure_dir(path)
  if not path or path == "" then
    return false, "Empty directory path"
  end
  if M.is_dir(path) then
    return true, nil
  end
  local ok = vim.fn.mkdir(path, "p")
  if ok == 0 and not M.is_dir(path) then
    return false, "Failed to create directory: " .. path
  end
  return true, nil
end

--- Read entire file synchronously
--- @param path string
--- @return string? content
--- @return string? err
function M.read_file(path)
  local fd, err = vim.uv.fs_open(path, "r", 438)
  if not fd then
    return nil, err
  end
  local stat, stat_err = vim.uv.fs_fstat(fd)
  if not stat then
    vim.uv.fs_close(fd)
    return nil, stat_err
  end
  local data, read_err = vim.uv.fs_read(fd, stat.size, 0)
  vim.uv.fs_close(fd)
  if not data then
    return nil, read_err
  end
  return data, nil
end

--- Write entire file synchronously (creating parent directories if needed)
--- @param path string
--- @param content string
--- @param mode? integer
--- @return boolean ok
--- @return string? err
function M.write_file(path, content, mode)
  local parent = vim.fs.dirname(path)
  if parent and parent ~= "" then
    local dir_ok, dir_err = M.ensure_dir(parent)
    if not dir_ok then
      return false, dir_err
    end
  end
  local fd, err = vim.uv.fs_open(path, "w", mode or 420)
  if not fd then
    return false, err
  end
  local bytes, write_err = vim.uv.fs_write(fd, content, 0)
  vim.uv.fs_close(fd)
  if not bytes then
    return false, write_err
  end
  return true, nil
end

--- Compute SHA-256 hex digest
--- @param content string
--- @return string
function M.sha256(content)
  return vim.fn.sha256(content)
end

--- Check if buffer is a special (non-file) buffer
--- @param bufnr integer
--- @return boolean
function M.is_special_buffer(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return true
  end
  local buftype = vim.bo[bufnr].buftype
  return buftype ~= ""
end

--- Check if buffer is unnamed
--- @param bufnr integer
--- @return boolean
function M.is_unnamed_buffer(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return true
  end
  return vim.api.nvim_buf_get_name(bufnr) == ""
end

--- Validate whether a buffer can be previewed
--- @param bufnr integer
--- @return boolean ok
--- @return string? reason
function M.validate_preview_buffer(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false, "Invalid buffer."
  end
  if M.is_special_buffer(bufnr) then
    return false, "Special buffers cannot be previewed."
  end
  if M.is_unnamed_buffer(bufnr) then
    return false, "Unnamed buffer cannot be previewed. Please save or name the buffer first."
  end
  return true, nil
end

--- Get buffer text content as a single string
--- @param bufnr integer
--- @return string
function M.get_buffer_content(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local content = table.concat(lines, "\n")
  if vim.bo[bufnr].endofline ~= false then
    content = content .. "\n"
  end
  return content
end

--- @async
--- `mkdir` async
--- @param path string
--- @param mode integer
--- @param thread thread
--- @return boolean ok
--- @return string | nil err
function M.mkdir_async(path, mode, thread)
  vim.uv.fs_mkdir(path, mode, function(err, ok)
    coroutine.resume(thread, err, ok)
  end)
  --- @type string|nil,boolean
  local err, ok = coroutine.yield()
  return ok, err
end

--- @async
--- Copy file async
--- @param src string
--- @param dest string
--- @param thread thread
--- @return boolean ok
--- @return string | nil err
function M.copyfile_async(src, dest, thread)
  vim.uv.fs_copyfile(src, dest, function(err, ok)
    coroutine.resume(thread, err, ok)
  end)
  --- @type string|nil,boolean
  local err, ok = coroutine.yield()
  return ok, err
end

--- Start coroutine
--- @param fn async fun(...: any)
function M.start_coroutine(fn)
  local thread = coroutine.create(function()
    local ok, err = pcall(fn)
    if not ok then
      log.error("Failed to start coroutine: %s", err)
    end
  end)

  coroutine.resume(thread)
  if coroutine.status(thread) == "dead" then
    error("Failed to start coroutine.")
  end
end

--- Get previewer paths (legacy compatibility helper)
--- @param opts DoxygenPreviewerOptions
--- @return DoxygenPreviewerPaths
function M.previewer_paths(opts)
  local root = vim.fs.joinpath(opts.tempdir, "doxygen-previewer")

  --- @class DoxygenPreviewerPaths
  local paths = {
    temp_root = root,
    temp_doxyfile = vim.fs.joinpath(root, "Doxyfile"),
    temp_htmldir = vim.fs.joinpath(root, "html"),
  }
  return paths
end

--- @param dir string
--- @param patterns string[]
--- @return { dir: string, match: string }?
local function find(dir, patterns)
  for _, pattern in ipairs(patterns) do
    local candidate = vim.fs.joinpath(dir, pattern)
    local stat = vim.uv.fs_stat(candidate)
    if stat and stat.type == "file" then
      return { dir = dir, match = pattern }
    end
  end
  return nil
end

--- Find file patterns upward from start_dir
--- @param patterns string[]
--- @param start_dir string
--- @return { dir: string, match: string }?
function M.find_upward(patterns, start_dir)
  if not start_dir or start_dir == "" then
    return nil
  end

  local match = find(start_dir, patterns)
  if match then
    return match
  end

  for dir in vim.fs.parents(start_dir) do
    match = find(dir, patterns)
    if match then
      return match
    end
  end
  return nil
end

return M

-- vim:ts=2:sts=2:sw=2:et:
