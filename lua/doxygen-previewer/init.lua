---@class DoxygenPreviewer
local M = {}

---@param opts? DoxygenPreviewerOptions
function M.setup(opts)
  return require("doxygen-previewer.config").setup(opts)
end

---@param opts? DoxygenPreviewerOptions
function M.open(opts)
  return require("doxygen-previewer.commands").open(opts)
end

---@param opts? DoxygenPreviewerOptions
function M.update(opts)
  return require("doxygen-previewer.commands").update(opts)
end

---@param opts? { immediate_cleanup?: boolean, cleanup_timeout_ms?: integer }
function M.stop(opts)
  return require("doxygen-previewer.commands").stop(opts)
end

function M.log()
  return require("doxygen-previewer.commands").log()
end

function M.open_temp_doxyfile()
  return require("doxygen-previewer.commands").open_temp_doxyfile()
end

---@return DoxygenPreviewerStatus
function M.status()
  return require("doxygen-previewer.commands").status()
end

function M.quickfix()
  return require("doxygen-previewer.commands").quickfix()
end

return M

-- vim:ts=2:sts=2:sw=2:et:
