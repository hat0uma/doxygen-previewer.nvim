--- This module is responsible for logging the output of the doxygen command.
---@class DoxygenPreviewerLogMod: prelive.log.Logger
local M = {}
M.LOGFILE_PATH = vim.fs.joinpath(vim.fn.stdpath("log"), "doxygen-previewer.log")

---@type prelive.log.Logger | nil
local logger

---@return table
local function create_fallback_logger()
  local function format_msg(fmt, ...)
    if select("#", ...) == 0 then
      return tostring(fmt)
    end
    local ok, formatted = pcall(string.format, fmt, ...)
    return ok and formatted or tostring(fmt)
  end

  local function emit(level, fmt, ...)
    local msg = format_msg(fmt, ...)
    if level >= vim.log.levels.INFO then
      vim.notify(msg, level, { title = "doxygen-previewer" })
    end
  end

  return {
    trace = function(fmt, ...)
      emit(vim.log.levels.TRACE, fmt, ...)
    end,
    debug = function(fmt, ...)
      emit(vim.log.levels.DEBUG, fmt, ...)
    end,
    info = function(fmt, ...)
      emit(vim.log.levels.INFO, fmt, ...)
    end,
    warn = function(fmt, ...)
      emit(vim.log.levels.WARN, fmt, ...)
    end,
    error = function(fmt, ...)
      emit(vim.log.levels.ERROR, fmt, ...)
    end,
  }
end

--- Setup logger
---@return prelive.log.Logger
function M.setup()
  local ok, prelive_log = pcall(require, "prelive.core.log")
  if ok and prelive_log and type(prelive_log.new_logger) == "function" then
    logger = prelive_log.new_logger()
    logger.add_notify_handler(vim.log.levels.INFO, { title = "doxygen-previewer" })
    logger.add_file_handler(vim.log.levels.DEBUG, {
      file_path = M.LOGFILE_PATH,
      max_backups = 0,
      max_file_size = 1024 * 1024,
    })
  else
    logger = create_fallback_logger()
  end
  return logger
end

return setmetatable(M, {
  __index = function(_, key)
    if not logger then
      return M.setup()[key]
    else
      return logger[key]
    end
  end,
})

-- vim:ts=2:sts=2:sw=2:et:
