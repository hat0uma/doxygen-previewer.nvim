local util = require("doxygen-previewer.util")

--- @class DoxygenPreviewerCachePaths
--- @field root string
--- @field base_dir string
--- @field base_html string
--- @field project_tag string
--- @field overlay_a string
--- @field overlay_a_html string
--- @field overlay_b string
--- @field overlay_b_html string
--- @field shadow_dir string
--- @field doxyfile_base string
--- @field doxyfile_fast string
--- @field filtered_tag string

--- @class DoxygenPreviewerCacheEntry
--- @field changedtick integer
--- @field sha256 string
--- @field extra_key string

--- @class DoxygenPreviewerCache
--- @field project_key string
--- @field proj_hash string
--- @field paths DoxygenPreviewerCachePaths
--- @field active_slot "a"|"b"|nil
--- @field entries table<integer, DoxygenPreviewerCacheEntry>
local Cache = {}
Cache.__index = Cache

local M = {}

--- Compute short project hash
--- @param project_key string
--- @return string
function M.project_hash(project_key)
  local normalized = util.normalize_path(project_key or "")
  return util.sha256(normalized):sub(1, 16)
end

--- Create a project-isolated cache manager
--- @param tempdir string
--- @param project_key string
--- @return DoxygenPreviewerCache
function M.new(tempdir, project_key)
  local proj_hash = M.project_hash(project_key)
  local root = vim.fs.joinpath(tempdir, "doxygen-previewer", proj_hash)
  local base_dir = vim.fs.joinpath(root, "base")
  local overlay_a = vim.fs.joinpath(root, "overlay_a")
  local overlay_b = vim.fs.joinpath(root, "overlay_b")

  local self = setmetatable({
    project_key = project_key,
    proj_hash = proj_hash,
    paths = {
      root = root,
      base_dir = base_dir,
      base_html = vim.fs.joinpath(base_dir, "html"),
      project_tag = vim.fs.joinpath(base_dir, "project.tag"),
      overlay_a = overlay_a,
      overlay_a_html = vim.fs.joinpath(overlay_a, "html"),
      overlay_b = overlay_b,
      overlay_b_html = vim.fs.joinpath(overlay_b, "html"),
      shadow_dir = vim.fs.joinpath(root, "shadow"),
      doxyfile_base = vim.fs.joinpath(root, "Doxyfile.base"),
      doxyfile_fast = vim.fs.joinpath(root, "Doxyfile.fast"),
      filtered_tag = vim.fs.joinpath(root, "filtered.tag"),
    },
    active_slot = nil,
    entries = {},
  }, Cache)

  return self
end

--- Ensure all cache directories exist
--- @return boolean ok
--- @return string? err
function Cache:ensure_dirs()
  local dirs = {
    self.paths.root,
    self.paths.base_dir,
    self.paths.base_html,
    self.paths.overlay_a,
    self.paths.overlay_a_html,
    self.paths.overlay_b,
    self.paths.overlay_b_html,
    self.paths.shadow_dir,
  }
  for _, dir in ipairs(dirs) do
    local ok, err = util.ensure_dir(dir)
    if not ok then
      return false, err
    end
  end
  return true, nil
end

--- Return current active slot ("a" or "b", defaulting to "a")
--- @return "a"|"b"
function Cache:current_slot()
  return self.active_slot or "a"
end

--- Return overlay directory for a given slot
--- @param slot "a"|"b"
--- @return string
function Cache:overlay_dir(slot)
  return slot == "b" and self.paths.overlay_b or self.paths.overlay_a
end

--- Return html directory for a given slot
--- @param slot "a"|"b"
--- @return string
function Cache:html_dir(slot)
  return slot == "b" and self.paths.overlay_b_html or self.paths.overlay_a_html
end

--- Return current active overlay directory
--- @return string
function Cache:current_overlay_dir()
  return self:overlay_dir(self:current_slot())
end

--- Return current active html directory
--- @return string
function Cache:current_html_dir()
  return self:html_dir(self:current_slot())
end

--- Return the inactive slot for double-buffered builds
--- @param double_buffer? boolean If false, reuse current slot
--- @return "a"|"b"
function Cache:next_slot(double_buffer)
  if self.active_slot == nil then
    return "a"
  end
  if double_buffer == false then
    return self.active_slot
  end
  return self.active_slot == "a" and "b" or "a"
end

--- Commit a built slot as the active slot
--- @param slot "a"|"b"
--- @return string html_dir
function Cache:commit_slot(slot)
  self.active_slot = slot
  return self:html_dir(slot)
end

--- Compute a collision-free shadow file path preserving basename
--- @param filepath string
--- @return string
function Cache:shadow_path(filepath)
  local norm = util.normalize_path(filepath)
  local hash = util.sha256(norm):sub(1, 12)
  local basename = vim.fn.fnamemodify(filepath, ":t")
  if basename == "" then
    basename = "untitled.txt"
  end
  return vim.fs.joinpath(self.paths.shadow_dir, hash, basename)
end

--- Check whether a buffer's content & build context are unchanged since last build
--- @param bufnr integer
--- @param changedtick integer
--- @param content_hash string
--- @param extra_key? string
--- @return boolean
function Cache:is_unchanged(bufnr, changedtick, content_hash, extra_key)
  local entry = self.entries[bufnr]
  if not entry then
    return false
  end
  local key = extra_key or ""
  if entry.extra_key ~= key then
    return false
  end
  if entry.changedtick == changedtick then
    return true
  end
  return entry.sha256 == content_hash
end

--- Record a successful build snapshot for a buffer
--- @param bufnr integer
--- @param changedtick integer
--- @param content_hash string
--- @param extra_key? string
function Cache:mark_built(bufnr, changedtick, content_hash, extra_key)
  self.entries[bufnr] = {
    changedtick = changedtick,
    sha256 = content_hash,
    extra_key = extra_key or "",
  }
end

--- Invalidate cached build state for one buffer or all buffers
--- @param bufnr? integer
function Cache:invalidate(bufnr)
  if bufnr ~= nil then
    self.entries[bufnr] = nil
  else
    self.entries = {}
  end
end

return M

-- vim:ts=2:sts=2:sw=2:et:
