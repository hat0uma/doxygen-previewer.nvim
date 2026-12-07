--- @class DoxygenPreviewerConfig
local M = {}

--- @class DoxygenPreviewerLiveUpdateOptions
--- @field enabled? boolean
--- @field debounce_ms? integer

--- @class DoxygenPreviewerDiagnosticsOptions
--- @field enabled? boolean
--- @field quickfix? boolean

--- @class DoxygenPreviewerPreliveOptions
--- @field reload_mode? string
--- @field morph_selector? string

--- @class DoxygenPreviewerDoxygenOptions
--- @field cmd? string
--- @field doxyfile_patterns? string[]
--- @field fallback_cwd? fun(bufnr?: integer): string?
--- @field override_options? table<string, string|boolean|string[]|table|fun(): (string|boolean|string[]|table|nil)>

--- @class DoxygenPreviewerOptions
--- @field tempdir? string
--- @field update_on_save? boolean
--- @field live_update? DoxygenPreviewerLiveUpdateOptions
--- @field build_mode? "fast"|"hybrid"
--- @field follow_buffer? boolean
--- @field sync_cursor? boolean
--- @field diagnostics? DoxygenPreviewerDiagnosticsOptions
--- @field prelive? DoxygenPreviewerPreliveOptions
--- @field doxygen? DoxygenPreviewerDoxygenOptions
M.defaults = {
  --- Path to output doxygen results
  tempdir = vim.fn.stdpath("cache"),
  --- If true, update automatically when saving.
  update_on_save = true,
  --- Live preview without saving.
  live_update = {
    enabled = true,
    debounce_ms = 300,
  },
  --- Build strategy: "fast" (single-file only) or "hybrid" (fast + background project tagfile).
  build_mode = "hybrid",
  --- Automatically follow buffer switches within the session.
  follow_buffer = true,
  --- Synchronize preview scroll/page with cursor symbol or buffer changes.
  sync_cursor = true,
  --- Doxygen warning/error diagnostics integration.
  diagnostics = {
    enabled = true,
    quickfix = false,
  },
  --- prelive.nvim options.
  prelive = {
    reload_mode = "morph",
    morph_selector = "#doc-content",
  },
  --- doxygen settings section
  doxygen = {
    --- doxygen executable
    cmd = "doxygen",
    --- doxyfile pattern.
    --- Search upward from the parent directory of the file to be previewed and use the first match.
    --- The directory matching the pattern is used as the cwd when doxygen is run.
    --- If not matched, doxygen's default settings will be used.
    doxyfile_patterns = {
      "Doxyfile",
      "doc/Doxyfile",
    },
    --- If the pattern in `doxyfile_patterns` setting is not found, use this parameter as cwd when running doxygen.
    --- @param bufnr? integer
    --- @return string?
    fallback_cwd = function(bufnr)
      bufnr = bufnr or vim.api.nvim_get_current_buf()
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name == "" then
        return vim.fn.getcwd()
      end
      return vim.fs.dirname(name) or vim.fn.getcwd()
    end,
    --- doxygen options to override.
    --- For details, see [Doxygen configuration](https://www.doxygen.nl/manual/config.html).
    --- Also, other options related to generation are overridden by default. see `Doxygen Options` section in README.md.
    --- If a function is specified in the value, it will be evaluated at runtime.
    --- Set a value to `false` to opt out of a default override option.
    --- @type table<string, string|boolean|string[]|table|fun(): (string|boolean|string[]|table|nil)>
    override_options = {},
  },
}

--- @type DoxygenPreviewerOptions
M.options = {}

--- Get config
--- @param opts? DoxygenPreviewerOptions
--- @return DoxygenPreviewerOptions
function M.get(opts)
  return vim.tbl_deep_extend("force", {}, M.defaults, M.options or {}, opts or {})
end

--- Setup `doxygen-previewer.nvim`
--- @param opts? DoxygenPreviewerOptions
function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", {}, M.defaults, opts or {})
end

return M

-- vim:ts=2:sts=2:sw=2:et:
