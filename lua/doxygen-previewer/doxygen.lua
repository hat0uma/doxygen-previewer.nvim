local util = require("doxygen-previewer.util")

local M = {}

local HEADER_EXTS = { ".h", ".hpp", ".hh", ".hxx" }
local SOURCE_EXTS = { ".c", ".cpp", ".cc", ".cxx" }

local HEADER_SET = {}
for _, ext in ipairs(HEADER_EXTS) do
  HEADER_SET[ext] = true
end

local SOURCE_SET = {}
for _, ext in ipairs(SOURCE_EXTS) do
  SOURCE_SET[ext] = true
end

--- Quote a single Doxyfile token if needed
--- @param val string
--- @return string
function M.quote_token(val)
  local s = tostring(val)
  if s == "" then
    return '""'
  end
  if s:sub(1, 1) == '"' and s:sub(-1) == '"' and #s >= 2 then
    return s
  end
  if s:find("[%s#\"'\\$]") then
    local escaped = s:gsub("\\", "\\\\"):gsub('"', '\\"')
    return '"' .. escaped .. '"'
  end
  return s
end

--- Format a Doxyfile value (string or string[])
--- @param val string|string[]
--- @return string
function M.format_value(val)
  if type(val) == "table" then
    local parts = {}
    for _, item in ipairs(val) do
      table.insert(parts, M.quote_token(tostring(item)))
    end
    return table.concat(parts, " ")
  end
  return M.quote_token(tostring(val))
end

--- Find companion header/source pair files in same directory and include/ <-> src/
--- @param filepath string
--- @return string[]
function M.find_pair_files(filepath)
  if not filepath or filepath == "" then
    return {}
  end

  local norm = util.normalize_path(filepath)
  local dir = vim.fs.dirname(norm)
  local filename = vim.fn.fnamemodify(norm, ":t")
  local stem, ext = filename:match("^(.*)(%.[^%.]+)$")
  if not stem or not ext then
    return {}
  end

  local ext_lower = ext:lower()
  local target_exts
  if HEADER_SET[ext_lower] then
    target_exts = SOURCE_EXTS
  elseif SOURCE_SET[ext_lower] then
    target_exts = HEADER_EXTS
  else
    return {}
  end

  local candidate_dirs = {}
  local seen_dirs = {}
  local function add_dir(d)
    if not d or d == "" then
      return
    end
    local nd = util.normalize_path(d)
    if not seen_dirs[nd] then
      seen_dirs[nd] = true
      table.insert(candidate_dirs, nd)
    end
  end

  add_dir(dir)

  -- Map include/ <-> src/ (preserving subdirectories and also checking direct root)
  local prefix, mid, suffix = dir:match("^(.*)/(include)(/.*)$")
  if not prefix then
    prefix, mid = dir:match("^(.*)/(include)$")
    suffix = ""
  end
  if prefix and mid == "include" then
    add_dir(prefix .. "/src" .. suffix)
    if suffix ~= "" then
      add_dir(prefix .. "/src")
    end
  else
    prefix, mid, suffix = dir:match("^(.*)/(src)(/.*)$")
    if not prefix then
      prefix, mid = dir:match("^(.*)/(src)$")
      suffix = ""
    end
    if prefix and mid == "src" then
      add_dir(prefix .. "/include" .. suffix)
      if suffix ~= "" then
        add_dir(prefix .. "/include")
      end
    end
  end

  local pairs_found = {}
  local seen_files = { [norm] = true }
  for _, cdir in ipairs(candidate_dirs) do
    for _, t_ext in ipairs(target_exts) do
      local candidate = util.normalize_path(vim.fs.joinpath(cdir, stem .. t_ext))
      if not seen_files[candidate] and util.is_file(candidate) then
        seen_files[candidate] = true
        table.insert(pairs_found, candidate)
      end
    end
  end

  return pairs_found
end

--- Collect INPUT files: target file (or shadow fallback if unsaved new file) + pair files
--- @param filepath string
--- @param shadow_fallback? string
--- @return string[]
function M.collect_input_files(filepath, shadow_fallback)
  local inputs = {}
  local seen = {}
  local function add(p)
    local norm = util.normalize_path(p)
    if norm ~= "" and not seen[norm] then
      seen[norm] = true
      table.insert(inputs, norm)
    end
  end

  if shadow_fallback and shadow_fallback ~= "" then
    add(shadow_fallback)
  else
    add(filepath)
  end

  for _, pair_file in ipairs(M.find_pair_files(filepath)) do
    add(pair_file)
  end

  return inputs
end

--- Build lightweight fast-mode (Tier 2) default override options
--- @param output_dir string
--- @param input_files string[]
--- @return table<string, any>
function M.fast_default_options(output_dir, input_files)
  return {
    INPUT = input_files,
    RECURSIVE = "NO",
    EXTRACT_ALL = "YES",
    SEARCH_INCLUDES = "NO",

    OUTPUT_DIRECTORY = util.normalize_path(output_dir),
    HTML_OUTPUT = "html",
    HTML_FILE_EXTENSION = ".html",
    SHORT_NAMES = "NO",
    CASE_SENSE_NAMES = "NO",
    CREATE_SUBDIRS = "NO",
    GENERATE_HTML = "YES",
    GENERATE_LATEX = "NO",
    GENERATE_MAN = "NO",
    GENERATE_RTF = "NO",
    GENERATE_XML = "NO",

    HAVE_DOT = "NO",
    CLASS_GRAPH = "NO",
    COLLABORATION_GRAPH = "NO",
    CALL_GRAPH = "NO",
    CALLER_GRAPH = "NO",
    INCLUDE_GRAPH = "NO",
    INCLUDED_BY_GRAPH = "NO",
    DIRECTORY_GRAPH = "NO",
    GRAPHICAL_HIERARCHY = "NO",
    GROUP_GRAPHS = "NO",
    SEARCHENGINE = "NO",
    VERBATIM_HEADERS = "NO",
    SOURCE_BROWSER = "NO",
    INLINE_SOURCES = "NO",

    QUIET = "YES",
    WARNINGS = "YES",
    WARN_IF_DOC_ERROR = "YES",
    WARN_FORMAT = "$file:$line: $text",
    WARN_LOGFILE = "",
  }
end

--- Build project-wide base (Tier 1) default override options
--- @param base_dir string
--- @param project_tag string
--- @param cwd string
--- @param has_user_doxyfile boolean
--- @return table<string, any>
function M.base_default_options(base_dir, project_tag, cwd, has_user_doxyfile)
  local opts = {
    OUTPUT_DIRECTORY = util.normalize_path(base_dir),
    GENERATE_TAGFILE = util.normalize_path(project_tag),
    HTML_OUTPUT = "html",
    HTML_FILE_EXTENSION = ".html",
    SHORT_NAMES = "NO",
    CASE_SENSE_NAMES = "NO",
    CREATE_SUBDIRS = "NO",
    GENERATE_HTML = "YES",
    GENERATE_LATEX = "NO",
    GENERATE_MAN = "NO",
    GENERATE_RTF = "NO",
    GENERATE_XML = "NO",
    EXTRACT_ALL = "YES",

    HAVE_DOT = "NO",
    CLASS_GRAPH = "NO",
    COLLABORATION_GRAPH = "NO",
    CALL_GRAPH = "NO",
    CALLER_GRAPH = "NO",
    INCLUDE_GRAPH = "NO",
    INCLUDED_BY_GRAPH = "NO",
    DIRECTORY_GRAPH = "NO",
    GRAPHICAL_HIERARCHY = "NO",
    GROUP_GRAPHS = "NO",
    SEARCHENGINE = "NO",
    VERBATIM_HEADERS = "NO",
    SOURCE_BROWSER = "NO",
    INLINE_SOURCES = "NO",

    QUIET = "YES",
    WARNINGS = "YES",
    WARN_IF_DOC_ERROR = "YES",
    WARN_FORMAT = "$file:$line: $text",
    WARN_LOGFILE = "",
  }

  if not has_user_doxyfile then
    opts.INPUT = util.normalize_path(cwd)
    opts.RECURSIVE = "YES"
    opts.EXCLUDE_PATTERNS = { "*/.git/*", "*/.svn/*", "*/node_modules/*", "*/build/*" }
  end

  return opts
end

--- Legacy compatible wrapper for default_override_options
--- @param opts DoxygenPreviewerOptions
--- @param paths DoxygenPreviewerPaths
--- @return table<string, any>
function M.default_override_options(opts, paths)
  local bufnr = vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(bufnr)
  local inputs = name ~= "" and M.collect_input_files(name) or { "." }
  return M.fast_default_options(paths.temp_root, inputs)
end

--- Merge default options with user override_options (supporting functions, +=, and false opt-out)
--- @param defaults table<string, any>
--- @param user_overrides? table<string, any>
--- @return table<string, any>
function M.merge_options(defaults, user_overrides)
  local merged = vim.deepcopy(defaults)
  if not user_overrides then
    return merged
  end
  for k, v in pairs(user_overrides) do
    local resolved = v
    if type(v) == "function" then
      resolved = v()
    end
    if resolved == false or resolved == nil then
      merged[k] = nil
    else
      merged[k] = resolved
    end
  end
  return merged
end

--- Escape single-quoted string for POSIX sh
--- @param str string
--- @return string
local function sh_single_quote(str)
  return "'" .. tostring(str):gsub("'", "'\\''") .. "'"
end

--- Escape Lua long string or quoted string
--- @param str string
--- @return string
local function lua_quote(str)
  return string.format("%q", tostring(str))
end

--- Prepare shadow file and optional FILTER_PATTERNS script for unsaved live preview
--- @param cache DoxygenPreviewerCache
--- @param filepath string
--- @param content string
--- @param is_windows? boolean Optional override for testing
--- @return { shadow_path: string, exists_on_disk: boolean, filter_script?: string, filter_pattern?: string }?
--- @return string? err
function M.prepare_shadow_live_preview(cache, filepath, content, is_windows)
  local shadow_path = cache:shadow_path(filepath)
  local ok, err = util.write_file(shadow_path, content, 384) -- 0600
  if not ok then
    return nil, "Failed to write shadow file: " .. tostring(err)
  end

  local norm_target = util.normalize_path(filepath)
  local norm_shadow = util.normalize_path(shadow_path)
  local exists_on_disk = util.is_file(filepath)

  if not exists_on_disk then
    return {
      shadow_path = norm_shadow,
      exists_on_disk = false,
    }, nil
  end

  local basename = vim.fn.fnamemodify(norm_target, ":t")
  local hash = util.sha256(norm_target):sub(1, 12)
  local use_win = is_windows
  if use_win == nil then
    use_win = util.is_windows()
  end

  local filter_script
  local filter_cmd

  if use_win then
    filter_script = util.normalize_path(vim.fs.joinpath(cache.paths.shadow_dir, "filter_" .. hash .. ".lua"))
    local script_body = table.concat({
      "local target = " .. lua_quote(norm_target),
      "local shadow = " .. lua_quote(norm_shadow),
      "local arg_path = (_G.arg and _G.arg[1]) or ''",
      "local norm_arg = arg_path:gsub('\\\\', '/')",
      "local src = (norm_arg == target or norm_arg:sub(-#target) == target) and shadow or arg_path",
      "local f = io.open(src, 'rb')",
      "if f then",
      "  io.write(f:read('*a') or '')",
      "  f:close()",
      "end",
      "",
    }, "\n")
    local wok, werr = util.write_file(filter_script, script_body, 384)
    if not wok then
      return nil, "Failed to write Windows filter script: " .. tostring(werr)
    end
    local nvim_bin = util.normalize_path(vim.v.progpath or "nvim")
    local q_nvim = '"' .. nvim_bin:gsub('"', '\\"') .. '"'
    local q_script = '"' .. filter_script:gsub('"', '\\"') .. '"'
    filter_cmd = string.format("%s --headless --clean -u NONE -l %s", q_nvim, q_script)
  else
    filter_script = util.normalize_path(vim.fs.joinpath(cache.paths.shadow_dir, "filter_" .. hash .. ".sh"))
    local script_body = table.concat({
      "#!/bin/sh",
      "TARGET=" .. sh_single_quote(norm_target),
      "SHADOW=" .. sh_single_quote(norm_shadow),
      'if [ "$1" = "$TARGET" ]; then',
      '  cat "$SHADOW"',
      "else",
      '  cat "$1"',
      "fi",
      "",
    }, "\n")
    local wok, werr = util.write_file(filter_script, script_body, 448) -- 0700
    if not wok then
      return nil, "Failed to write POSIX filter script: " .. tostring(werr)
    end
    pcall(vim.uv.fs_chmod, filter_script, 448)
    filter_cmd = filter_script:find("%s") and ('"' .. filter_script:gsub('"', '\\"') .. '"') or filter_script
  end

  local escaped_cmd = filter_cmd:gsub('"', '\\"')
  local filter_pattern = string.format('*%s="%s"', basename, escaped_cmd)

  return {
    shadow_path = norm_shadow,
    exists_on_disk = true,
    filter_script = filter_script,
    filter_pattern = filter_pattern,
  }, nil
end

--- Render a Doxyfile content string with @INCLUDE, sorted keys, += support, quoting, and trailing newline
--- @param options table<string, any>
--- @param user_doxyfile_path? string
--- @return string
function M.render_doxyfile(options, user_doxyfile_path)
  local lines = {}

  if user_doxyfile_path and user_doxyfile_path ~= "" then
    local abs_path = util.normalize_path(vim.fn.fnamemodify(user_doxyfile_path, ":p"))
    local dir = util.normalize_path(vim.fs.dirname(abs_path))
    table.insert(lines, string.format('@INCLUDE_PATH += "%s"', dir:gsub('"', '\\"')))
    table.insert(lines, string.format('@INCLUDE = "%s"', abs_path:gsub('"', '\\"')))
  else
    -- Minimal standalone Doxyfile without invoking `doxygen -g`
    if options.PROJECT_NAME == nil then
      table.insert(lines, 'PROJECT_NAME = "Preview"')
    end
  end

  local keys = {}
  for k, v in pairs(options) do
    if v ~= false and v ~= nil then
      table.insert(keys, k)
    end
  end
  table.sort(keys)

  for _, raw_key in ipairs(keys) do
    local val = options[raw_key]
    local key = raw_key
    local op = "="

    if key:sub(-2) == "+=" then
      key = vim.trim(key:sub(1, -3))
      op = "+="
    elseif type(val) == "table" and val.op ~= nil and val.value ~= nil then
      op = val.op
      val = val.value
    end

    if val ~= false and val ~= nil then
      local formatted
      if type(val) == "table" and val.raw then
        formatted = tostring(val.raw)
      else
        formatted = M.format_value(val)
      end
      table.insert(lines, string.format("%s %s %s", key, op, formatted))
    end
  end

  return table.concat(lines, "\n") .. "\n"
end

--- Write a rendered Doxyfile to disk
--- @param doxyfile_path string
--- @param options table<string, any>
--- @param user_doxyfile_path? string
--- @return boolean ok
--- @return string? err
function M.write_doxyfile(doxyfile_path, options, user_doxyfile_path)
  local content = M.render_doxyfile(options, user_doxyfile_path)
  return util.write_file(doxyfile_path, content)
end

--- Find Doxyfile upward from preview_file
--- @param doxyfile_patterns string[]
--- @param preview_file string
--- @return { dir: string, match: string }?
function M.find_doxyfile(doxyfile_patterns, preview_file)
  if not preview_file or preview_file == "" then
    return nil
  end
  return util.find_upward(doxyfile_patterns, vim.fs.dirname(preview_file))
end

--- Decode basic XML entities
--- @param str string
--- @return string
local function xml_unescape(str)
  return (
    str
      :gsub("&lt;", "<")
      :gsub("&gt;", ">")
      :gsub("&amp;", "&")
      :gsub("&quot;", '"')
      :gsub("&apos;", "'")
  )
end

--- @class DoxygenTagIndex
--- @field files table<string, { html: string, name: string, path: string }>
--- @field compounds table<string, { kind: string, html: string, name: string }>
--- @field members table<string, { html: string, anchor: string, compound: string, kind: string }[]>

--- Parse a Doxygen XML tagfile (project.tag) into a lookup index
--- @param tagfile_path string
--- @return DoxygenTagIndex?
function M.parse_tagfile(tagfile_path)
  if not tagfile_path or not util.is_file(tagfile_path) then
    return nil
  end
  local xml = util.read_file(tagfile_path)
  if not xml or xml == "" then
    return nil
  end
  return M.parse_tagfile_content(xml)
end

--- Parse tagfile XML content string
--- @param xml string
--- @return DoxygenTagIndex
function M.parse_tagfile_content(xml)
  local index = {
    files = {},
    compounds = {},
    members = {},
  }

  for attrs, body in xml:gmatch("<compound%s+([^>]*)>(.-)</compound>") do
    local kind = attrs:match('kind="([^"]+)"') or ""
    local name = body:match("<name>(.-)</name>")
    local filename = body:match("<filename>(.-)</filename>")
    local path = body:match("<path>(.-)</path>") or ""

    if name then
      name = xml_unescape(vim.trim(name))
    end
    if filename then
      filename = xml_unescape(vim.trim(filename))
      if not filename:match("%.html?$") then
        filename = filename .. ".html"
      end
    end
    path = xml_unescape(vim.trim(path))

    if name and filename then
      if kind == "file" then
        local entry = { html = filename, name = name, path = util.normalize_path(path) }
        index.files[name] = entry
        if path ~= "" then
          local full = util.normalize_path(path .. "/" .. name)
          index.files[full] = entry
        end
      else
        local entry = { kind = kind, html = filename, name = name }
        index.compounds[name] = entry
        local short = name:match("([^:]+)$")
        if short and short ~= name and not index.compounds[short] then
          index.compounds[short] = entry
        end
      end

      -- Extract <member> entries inside this compound
      for m_attrs, m_body in body:gmatch("<member%s*([^>]*)>(.-)</member>") do
        local m_kind = m_attrs:match('kind="([^"]+)"') or ""
        local m_name = m_body:match("<name>(.-)</name>")
        local m_anchorfile = m_body:match("<anchorfile>(.-)</anchorfile>")
        local m_anchor = m_body:match("<anchor>(.-)</anchor>")

        if m_name then
          m_name = xml_unescape(vim.trim(m_name))
          local html_file = m_anchorfile and xml_unescape(vim.trim(m_anchorfile)) or filename
          if html_file ~= "" and not html_file:match("%.html?$") then
            html_file = html_file .. ".html"
          end
          local anchor = m_anchor and xml_unescape(vim.trim(m_anchor)) or ""

          index.members[m_name] = index.members[m_name] or {}
          table.insert(index.members[m_name], {
            html = html_file,
            anchor = anchor,
            compound = name,
            kind = m_kind,
          })

          -- Also index qualified compound::member
          if kind ~= "file" then
            local qualified = name .. "::" .. m_name
            index.members[qualified] = index.members[qualified] or {}
            table.insert(index.members[qualified], {
              html = html_file,
              anchor = anchor,
              compound = name,
              kind = m_kind,
            })
          end
        end
      end
    end
  end

  return index
end

--- Resolve (html_file, anchor) from tag index by symbol name and/or filepath
--- @param index DoxygenTagIndex?
--- @param symbol? string
--- @param filepath? string
--- @return string? html_file
--- @return string? anchor
function M.resolve_tag_target(index, symbol, filepath)
  if not index then
    return nil, nil
  end

  if symbol and symbol ~= "" then
    local compound = index.compounds[symbol]
    if compound then
      return compound.html, nil
    end

    local members = index.members[symbol]
    if members and #members > 0 then
      local chosen = members[1]
      -- Prefer member matching current file basename if available
      if filepath and filepath ~= "" then
        local base = vim.fn.fnamemodify(filepath, ":t")
        for _, m in ipairs(members) do
          if m.compound == base then
            chosen = m
            break
          end
        end
      end
      return chosen.html, (chosen.anchor ~= "" and chosen.anchor or nil)
    end
  end

  if filepath and filepath ~= "" then
    local norm = util.normalize_path(filepath)
    if index.files[norm] then
      return index.files[norm].html, nil
    end
    local base = vim.fn.fnamemodify(norm, ":t")
    if index.files[base] then
      return index.files[base].html, nil
    end
    for key, entry in pairs(index.files) do
      if norm:sub(-#key) == key then
        return entry.html, nil
      end
    end
  end

  return nil, nil
end

--- Filter out <compound> blocks originating from currently edited files to avoid TAGFILES self-collision
--- @param src_tag_path string
--- @param dst_tag_path string
--- @param exclude_files string[]
--- @return boolean ok
--- @return string? err
function M.create_filtered_tagfile(src_tag_path, dst_tag_path, exclude_files)
  local xml, err = util.read_file(src_tag_path)
  if not xml then
    return false, err
  end

  local filtered = M.filter_tagfile_content(xml, exclude_files)
  return util.write_file(dst_tag_path, filtered)
end

--- Filter tagfile XML string in memory
--- @param xml string
--- @param exclude_files string[]
--- @return string
function M.filter_tagfile_content(xml, exclude_files)
  local exclude_basenames = {}
  local exclude_paths = {}
  for _, f in ipairs(exclude_files or {}) do
    local norm = util.normalize_path(f)
    exclude_paths[norm] = true
    local base = vim.fn.fnamemodify(norm, ":t")
    if base ~= "" then
      exclude_basenames[base] = true
    end
  end

  local function should_exclude_file(name, path)
    if not name or name == "" then
      return false
    end
    local clean_name = xml_unescape(vim.trim(name))
    local norm_name = util.normalize_path(clean_name)
    local base = vim.fn.fnamemodify(norm_name, ":t")
    if exclude_basenames[base] or exclude_paths[norm_name] then
      return true
    end
    if path and path ~= "" then
      local full = util.normalize_path(xml_unescape(vim.trim(path)) .. "/" .. clean_name)
      if exclude_paths[full] then
        return true
      end
    end
    return false
  end

  local result = xml:gsub("([ \t]*<compound%s+([^>]*)>(.-)</compound>[ \t]*\r?\n?)", function(full_block, attrs, body)
    local kind = attrs:match('kind="([^"]+)"') or ""
    if kind == "file" then
      local name = body:match("<name>(.-)</name>")
      local path = body:match("<path>(.-)</path>")
      if should_exclude_file(name, path) then
        return ""
      end
    else
      -- Exclude classes/structs/etc. whose <includes> points to an excluded file
      for inc in body:gmatch("<includes[^>]*>(.-)</includes>") do
        if should_exclude_file(inc, nil) then
          return ""
        end
      end
    end
    return full_block
  end)

  return result
end

--- Get HTML name from source file (fallback when tagfile lookup does not match)
--- @param bufnr_or_path integer|string
--- @return string
function M.get_html_name(bufnr_or_path)
  local filepath
  if type(bufnr_or_path) == "number" then
    filepath = vim.api.nvim_buf_get_name(bufnr_or_path)
  else
    filepath = tostring(bufnr_or_path or "")
  end
  local file = vim.fn.fnamemodify(filepath, ":t")
  return file
    :gsub("_", "__")
    :gsub("%-", "-")
    :gsub(":", "_1")
    :gsub("/", "_2")
    :gsub("<", "_3")
    :gsub(">", "_4")
    :gsub("%*", "_5")
    :gsub("&", "_6")
    :gsub("|", "_7")
    :gsub("%.", "_8")
    :gsub("!", "_9")
    :gsub(",", "_00")
    :gsub(" ", "_01")
    :gsub("{", "_02")
    :gsub("}", "_03")
    :gsub("%?", "_04")
    :gsub("%^", "_05")
    :gsub("%%", "_06")
    :gsub("%(", "_07")
    :gsub("%)", "_08")
    :gsub("%+", "_09")
    :gsub("=", "_0a")
    :gsub("%$", "_0b")
    :gsub("\\", "_0c")
    :gsub("@", "_0d")
    :gsub("%]", "_0e")
    :gsub("%[", "_0f")
    :gsub("#", "_0g")
    :gsub('"', "_0h")
    :gsub("~", "_0i")
    :gsub("'", "_0j")
    :gsub(";", "_0k")
    :gsub("`", "_0l")
    :gsub("%u", function(c)
      return "_" .. c:lower()
    end) .. ".html"
end

--- Resolve HTML filename for a buffer, preferring tagfile index and falling back to get_html_name
--- @param bufnr integer
--- @param tag_index? DoxygenTagIndex
--- @return string
function M.resolve_html_name(bufnr, tag_index)
  local filepath = vim.api.nvim_buf_get_name(bufnr)
  if tag_index then
    local html = M.resolve_tag_target(tag_index, nil, filepath)
    if html then
      return html
    end
  end
  return M.get_html_name(bufnr)
end

--- Spawn doxygen asynchronously and return the vim.SystemObj handle
--- @param cmd string
--- @param doxyfile_path string
--- @param cwd string
--- @param on_exit fun(obj: vim.SystemCompleted)
--- @return vim.SystemObj
function M.run_doxygen(cmd, doxyfile_path, cwd, on_exit)
  return vim.system({ cmd, doxyfile_path }, { cwd = cwd, text = true }, on_exit)
end

return M

-- vim:ts=2:sts=2:sw=2:et:
