local config = require("doxygen-previewer.config")
local diagnostics = require("doxygen-previewer.diagnostics")
local log = require("doxygen-previewer.log")
local runner = require("doxygen-previewer.runner")
local util = require("doxygen-previewer.util")

--- @class DoxygenPreviewerCmd
local M = {}

--- Generate docs and open viewer
--- @param opts? DoxygenPreviewerOptions
function M.open(opts)
  runner.open(opts)
end

--- Update docs
--- @param opts? DoxygenPreviewerOptions
function M.update(opts)
  runner.update(opts)
end

--- Stop preview and clean up all resources
--- @param opts? { immediate_cleanup?: boolean, cleanup_timeout_ms?: integer }
function M.stop(opts)
  runner.stop(opts)
end

--- Open log file
function M.log()
  vim.cmd.tabedit(log.LOGFILE_PATH)
end

--- Attempt to open a temporary Doxyfile
function M.open_temp_doxyfile()
  local doxyfile = runner.get_last_doxyfile()
  if not doxyfile or vim.uv.fs_stat(doxyfile) == nil then
    local legacy_paths = util.previewer_paths(config.get())
    if vim.uv.fs_stat(legacy_paths.temp_doxyfile) ~= nil then
      doxyfile = legacy_paths.temp_doxyfile
    else
      log.error("Temporary doxyfile does not exist. Run :DoxygenOpen to generate it.")
      return
    end
  end
  vim.cmd.tabedit(doxyfile)
end

--- Get current previewer status
--- @return DoxygenPreviewerStatus
function M.status()
  return runner.status()
end

--- Open Doxygen diagnostics in quickfix list
function M.quickfix()
  diagnostics.open_quickfix()
end

return M

-- vim:ts=2:sts=2:sw=2:et:
