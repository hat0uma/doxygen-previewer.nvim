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
--- @field bufnr integer
--- @field changedtick integer
--- @field sha256 string
--- @field extra_key string
--- @field slot "a"|"b"
--- @field generation integer

--- @class DoxygenPreviewerCache
--- @field project_key string
--- @field proj_hash string
--- @field session_tag string
--- @field paths DoxygenPreviewerCachePaths
--- @field active_slot "a"|"b"|nil
--- @field slot_generations table<"a"|"b", integer>
--- @field active_entry? DoxygenPreviewerCacheEntry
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

--- Create a project- and session-isolated cache manager
--- @param tempdir string
--- @param project_key string
--- @param session_tag? string
--- @return DoxygenPreviewerCache
function M.new(tempdir, project_key, session_tag)
  local proj_hash = M.project_hash(project_key)
  local tag = session_tag or string.format("pid-%d", vim.fn.getpid())
  local root = vim.fs.joinpath(tempdir, "doxygen-previewer", proj_hash, "sessions", tag)
  local base_dir = vim.fs.joinpath(root, "base")
  local overlay_a = vim.fs.joinpath(root, "overlay_a")
  local overlay_b = vim.fs.joinpath(root, "overlay_b")

  local self = setmetatable({
    project_key = project_key,
    proj_hash = proj_hash,
    session_tag = tag,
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
    slot_generations = { a = 0, b = 0 },
    active_entry = nil,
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

--- Recursively remove a directory safely
--- @param dir string
local function rm_rf(dir)
  if not dir or dir == "" then
    return
  end
  if vim.fs and type(vim.fs.rm) == "function" then
    pcall(vim.fs.rm, dir, { recursive = true, force = true })
    return
  end
  pcall(vim.fn.delete, dir, "rf")
end

--- Clean an overlay slot's HTML output directory before writing a new build
--- @param slot "a"|"b"
--- @return boolean ok
--- @return string? err
function Cache:clean_slot(slot)
  local html_dir = self:html_dir(slot)
  rm_rf(html_dir)
  self.slot_generations[slot] = (self.slot_generations[slot] or 0) + 1
  if self.active_entry and self.active_entry.slot == slot then
    self.active_entry = nil
  end
  return util.ensure_dir(html_dir)
end

--- Clean up this session's cache directory (including shadow files)
function Cache:cleanup_session()
  self.active_slot = nil
  self.active_entry = nil
  rm_rf(self.paths.root)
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

--- Check whether the currently served slot already holds an up-to-date build for this buffer.
--- Checks changedtick first and only invokes `get_content_hash` when changedtick differs.
--- @param bufnr integer
--- @param changedtick integer
--- @param content_hash_or_fn string | fun(): string
--- @param extra_key? string
--- @return boolean unchanged
--- @return string? computed_hash
function Cache:is_unchanged(bufnr, changedtick, content_hash_or_fn, extra_key)
  local entry = self.active_entry
  if not entry then
    return false, nil
  end
  if entry.bufnr ~= bufnr then
    return false, nil
  end
  if not self.active_slot or entry.slot ~= self.active_slot then
    return false, nil
  end
  if entry.generation ~= (self.slot_generations[entry.slot] or 0) then
    return false, nil
  end
  local key = extra_key or ""
  if entry.extra_key ~= key then
    return false, nil
  end
  if entry.changedtick == changedtick then
    return true, entry.sha256
  end
  local hash = type(content_hash_or_fn) == "function" and content_hash_or_fn() or content_hash_or_fn
  return entry.sha256 == hash, hash
end

--- Record a successful build snapshot for the currently active slot
--- @param bufnr integer
--- @param changedtick integer
--- @param content_hash string
--- @param extra_key? string
--- @param slot? "a"|"b"
function Cache:mark_built(bufnr, changedtick, content_hash, extra_key, slot)
  local target_slot = slot or self:current_slot()
  self.active_entry = {
    bufnr = bufnr,
    changedtick = changedtick,
    sha256 = content_hash,
    extra_key = extra_key or "",
    slot = target_slot,
    generation = self.slot_generations[target_slot] or 0,
  }
end

--- Invalidate cached build state
--- @param bufnr? integer
function Cache:invalidate(bufnr)
  if bufnr == nil or (self.active_entry and self.active_entry.bufnr == bufnr) then
    self.active_entry = nil
  end
end

return M

-- vim:ts=2:sts=2:sw=2:et:
