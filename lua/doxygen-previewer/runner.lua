local cache_mod = require("doxygen-previewer.cache")
local config = require("doxygen-previewer.config")
local diagnostics = require("doxygen-previewer.diagnostics")
local doxygen = require("doxygen-previewer.doxygen")
local log = require("doxygen-previewer.log")
local prelive = require("prelive")
local sync = require("doxygen-previewer.sync")
local util = require("doxygen-previewer.util")

local M = {}

M.STATE = {
  IDLE = "IDLE",
  DEBOUNCING = "DEBOUNCING",
  RUNNING = "RUNNING",
  CANCELING = "CANCELING",
  STOPPING = "STOPPING",
}

local AUGROUP_NAME = "doxygen-previewer"
local DEFAULT_CLEANUP_TIMEOUT_MS = 3000

--- @class DoxygenPreviewerStatus
--- @field state string
--- @field session_id integer
--- @field run_id integer
--- @field bufnr? integer
--- @field cwd? string
--- @field build_mode? string
--- @field tier1_state string
--- @field tier1_pending boolean
--- @field active_slot? string
--- @field active_base_slot? string
--- @field is_opened boolean
--- @field serve_key? string
--- @field serve_dir? string
--- @field base_serve_key? string
--- @field base_serve_dir? string
--- @field base_serve_url? string
--- @field doxyfile? string
--- @field diagnostics_count integer

local ctx = {
  state = M.STATE.IDLE,
  session_id = 0,
  run_id = 0,
  opts = nil, --- @type DoxygenPreviewerOptions?
  bufnr = nil, --- @type integer?
  cwd = nil, --- @type string?
  user_doxyfile_path = nil, --- @type string?
  cache = nil, --- @type DoxygenPreviewerCache?
  tag_index = nil, --- @type DoxygenTagIndex?
  serve_key = nil, --- @type string?
  serve_dir = nil, --- @type string?
  base_serve_key = nil, --- @type string?
  base_serve_dir = nil, --- @type string?
  base_serve_url = nil, --- @type string?
  is_opened = false,
  debounce_timer = nil, --- @type uv_timer_t?
  active_proc = nil, --- @type vim.SystemObj?
  pending_req = nil, --- @type table?
  tier1_proc = nil, --- @type vim.SystemObj?
  tier1_state = "idle",
  tier1_pending = false,
  last_doxyfile = nil, --- @type string?
}

--- Deferred session cache cleanups waiting for killed child processes to exit
--- @type table<integer, { cache: DoxygenPreviewerCache, remaining: integer, timer: uv_timer_t?, cleaned: boolean }>
local pending_cleanups = {}

--- Safely emit a User autocmd event
--- @param pattern string
--- @param data? table
local function emit_user_event(pattern, data)
  pcall(vim.api.nvim_exec_autocmds, "User", {
    pattern = pattern,
    data = data,
  })
end

--- Stop and close a uv timer safely
--- @param timer? uv_timer_t
local function close_uv_timer(timer)
  if timer then
    pcall(function()
      if not timer:is_closing() then
        timer:stop()
        timer:close()
      end
    end)
  end
end

--- Stop and close debounce timer if present
local function stop_timer()
  if ctx.debounce_timer then
    local t = ctx.debounce_timer
    ctx.debounce_timer = nil
    close_uv_timer(t)
  end
end

--- Finish deferred cache cleanup for a stopped session
--- @param session_id integer
local function finish_session_cleanup(session_id)
  local entry = pending_cleanups[session_id]
  if not entry or entry.cleaned then
    return
  end
  entry.cleaned = true
  pending_cleanups[session_id] = nil
  local t = entry.timer
  entry.timer = nil
  close_uv_timer(t)
  local ok, err = entry.cache:cleanup_session()
  if not ok then
    log.warn("Failed to clean up session cache: %s", tostring(err))
  end
end

--- Track exit of a process belonging to a possibly-stopped session
--- @param session_id integer
local function on_session_proc_exit(session_id)
  local entry = pending_cleanups[session_id]
  if not entry or entry.cleaned then
    return
  end
  entry.remaining = entry.remaining - 1
  if entry.remaining <= 0 then
    finish_session_cleanup(session_id)
  end
end

--- Flush all pending deferred cleanups immediately (e.g. on VimLeavePre)
local function flush_all_pending_cleanups()
  local ids = {}
  for sid in pairs(pending_cleanups) do
    ids[#ids + 1] = sid
  end
  for _, sid in ipairs(ids) do
    finish_session_cleanup(sid)
  end
end

--- Safely kill a running vim.SystemObj process
--- @param proc? vim.SystemObj
local function kill_proc(proc)
  if proc and type(proc.kill) == "function" then
    pcall(proc.kill, proc, "sigterm")
  end
end

--- Clear autocmd group safely
local function clear_autocmds()
  pcall(vim.api.nvim_del_augroup_by_name, AUGROUP_NAME)
end

--- Check whether a file path is inside the active project root (`ctx.cwd`)
--- @param filepath string
--- @param root string?
--- @return boolean
local function is_in_project(filepath, root)
  if not filepath or filepath == "" or not root or root == "" then
    return false
  end
  local norm_file = util.normalize_path(filepath)
  local norm_root = util.normalize_path(root):gsub("/+$", "")
  if util.is_windows() then
    norm_file = norm_file:lower()
    norm_root = norm_root:lower()
  end
  if norm_file == norm_root then
    return true
  end
  return norm_file:sub(1, #norm_root + 1) == (norm_root .. "/")
end

--- Extract same-origin path (e.g. "/static/2") from a prelive URL for TAGFILES
--- @param url? string
--- @return string?
local function extract_base_tag_url(url)
  if type(url) ~= "string" or url == "" then
    return nil
  end
  local rel = url:match("(/static/%d+)")
  if rel then
    return rel
  end
  return url:gsub("/+$", "")
end

local start_tier2_build
local trigger_build
local start_tier1_build

--- Launch Tier 2 (fast single-file + pair-file) build
--- @param req { bufnr?: integer, force?: boolean, navigate?: boolean, opts?: DoxygenPreviewerOptions }
start_tier2_build = function(req)
  if ctx.state == M.STATE.STOPPING or not ctx.cache or not ctx.opts then
    return
  end

  local opts = req.opts or ctx.opts
  local bufnr = req.bufnr or ctx.bufnr
  if not bufnr then
    ctx.state = M.STATE.IDLE
    return
  end

  local valid, reason = util.validate_preview_buffer(bufnr)
  if not valid then
    log.debug("Skipping build for buffer %s: %s", tostring(bufnr), tostring(reason))
    ctx.state = M.STATE.IDLE
    return
  end

  local filepath = vim.api.nvim_buf_get_name(bufnr)
  local changedtick = vim.api.nvim_buf_get_changedtick(bufnr)
  local active_project_tag = ctx.cache:current_project_tag()
  local has_tag = ctx.tier1_state == "ready"
    and ctx.base_serve_url ~= nil
    and active_project_tag ~= nil
    and util.is_file(active_project_tag)
  local extra_key = util.normalize_path(filepath)
    .. "|"
    .. (has_tag and ("tag:" .. ctx.base_serve_url .. ":" .. tostring(ctx.cache.active_base_slot)) or "notag")

  local content = nil
  local content_hash = nil
  local function get_content_hash()
    if not content_hash then
      content = util.get_buffer_content(bufnr)
      content_hash = util.sha256(content)
    end
    return content_hash
  end

  if not req.force and ctx.is_opened then
    local unchanged, computed = ctx.cache:is_unchanged(bufnr, changedtick, get_content_hash, extra_key)
    if unchanged then
      local active_html_dir = ctx.serve_dir or ctx.cache:current_html_dir()
      local cached_html_name = doxygen.resolve_html_name(bufnr, ctx.tag_index)
      local cached_html_path = vim.fs.joinpath(active_html_dir, cached_html_name)
      if util.is_file(cached_html_path) then
        log.debug("Buffer unchanged (changedtick=%d), skipping doxygen build.", changedtick)
        if req.navigate and ctx.serve_key then
          sync.sync_buffer({
            serve_key = ctx.serve_key,
            bufnr = bufnr,
            tag_index = ctx.tag_index,
          })
        end
        ctx.state = M.STATE.IDLE
        return
      end
    end
    content_hash = computed or content_hash
  end

  if not content then
    content = util.get_buffer_content(bufnr)
  end
  if not content_hash then
    content_hash = util.sha256(content)
  end

  local ok_dirs, dir_err = ctx.cache:ensure_dirs()
  if not ok_dirs then
    log.error("Failed to prepare cache directories: %s", tostring(dir_err))
    emit_user_event("DoxygenGenerateError", {
      tier = 2,
      bufnr = bufnr,
      reason = dir_err,
    })
    ctx.state = M.STATE.IDLE
    return
  end

  local supports_set_root = type(prelive.set_root) == "function"
  local next_slot = ctx.cache:next_slot(ctx.is_opened and supports_set_root)
  local output_dir = ctx.cache:overlay_dir(next_slot)

  -- Clean target inactive slot before generating so stale HTML does not linger
  local cok, cerr = ctx.cache:clean_slot(next_slot)
  if not cok then
    log.error("Failed to clean overlay slot %s: %s", next_slot, tostring(cerr))
    emit_user_event("DoxygenGenerateError", {
      tier = 2,
      bufnr = bufnr,
      reason = cerr,
    })
    ctx.state = M.STATE.IDLE
    return
  end

  -- Prepare unsaved live preview shadow file & filter script (no assert crash)
  local live, serr = doxygen.prepare_shadow_live_preview(ctx.cache, filepath, content)
  if not live then
    log.error("%s", tostring(serr))
    emit_user_event("DoxygenGenerateError", {
      tier = 2,
      bufnr = bufnr,
      reason = serr,
    })
    ctx.state = M.STATE.IDLE
    return
  end

  local shadow_map = {
    [live.shadow_path] = util.normalize_path(filepath),
  }

  local input_files
  if live.exists_on_disk then
    input_files = doxygen.collect_input_files(filepath)
  else
    -- Unsaved new buffer not yet on disk: pass shadow file directly to INPUT
    input_files = doxygen.collect_input_files(filepath, live.shadow_path)
  end

  local fast_opts = doxygen.fast_default_options(output_dir, input_files)
  if live.exists_on_disk and live.filter_pattern then
    fast_opts.FILTER_SOURCE_FILES = "YES"
    fast_opts.FILTER_PATTERNS = { raw = live.filter_pattern }
  end

  if has_tag and ctx.base_serve_url and active_project_tag then
    local fok, ferr = doxygen.create_filtered_tagfile(active_project_tag, ctx.cache.paths.filtered_tag, input_files)
    if fok then
      fast_opts["TAGFILES+="] = string.format("%s=%s", util.normalize_path(ctx.cache.paths.filtered_tag), ctx.base_serve_url)
    else
      log.warn("Failed to create filtered tagfile: %s", tostring(ferr))
    end
  end

  local merged_opts = doxygen.merge_options(fast_opts, opts.doxygen.override_options)
  local wok, werr = doxygen.write_doxyfile(ctx.cache.paths.doxyfile_fast, merged_opts, ctx.user_doxyfile_path)
  if not wok then
    log.error("Failed to write fast Doxyfile: %s", tostring(werr))
    emit_user_event("DoxygenGenerateError", {
      tier = 2,
      bufnr = bufnr,
      reason = werr,
    })
    ctx.state = M.STATE.IDLE
    return
  end
  ctx.last_doxyfile = ctx.cache.paths.doxyfile_fast
  ctx.bufnr = bufnr

  ctx.run_id = ctx.run_id + 1
  local my_session = ctx.session_id
  local my_run = ctx.run_id
  ctx.state = M.STATE.RUNNING

  emit_user_event("DoxygenGenerateStart", {
    tier = 2,
    bufnr = bufnr,
    run_id = my_run,
  })

  log.debug("Running Tier 2 doxygen (run_id=%d, slot=%s)...", my_run, next_slot)
  ctx.active_proc = doxygen.run_doxygen(opts.doxygen.cmd, ctx.cache.paths.doxyfile_fast, ctx.cwd, function(obj)
    vim.schedule(function()
      on_session_proc_exit(my_session)

      if my_session ~= ctx.session_id or ctx.state == M.STATE.STOPPING then
        return
      end
      if my_run ~= ctx.run_id then
        return
      end

      ctx.active_proc = nil

      -- If canceled in favor of a newer pending request, discard result and start pending build
      if ctx.state == M.STATE.CANCELING then
        local next_req = ctx.pending_req
        ctx.pending_req = nil
        ctx.state = M.STATE.IDLE
        if next_req then
          start_tier2_build(next_req)
        end
        return
      end

      if obj.stdout and obj.stdout ~= "" then
        log.debug(obj.stdout)
      end

      diagnostics.publish(obj.stderr, opts, {
        bufnr = bufnr,
        cwd = ctx.cwd,
        shadow_map = shadow_map,
      })

      local function finish_tier2_error(err_reason, code, stderr)
        emit_user_event("DoxygenGenerateError", {
          tier = 2,
          bufnr = bufnr,
          run_id = my_run,
          code = code,
          stderr = stderr,
          reason = err_reason,
        })
        ctx.state = M.STATE.IDLE
        if ctx.pending_req then
          local next_req = ctx.pending_req
          ctx.pending_req = nil
          start_tier2_build(next_req)
        end
      end

      if obj.code ~= 0 then
        log.error("doxygen exited with code %d.", obj.code)
        finish_tier2_error("doxygen exited with code " .. tostring(obj.code), obj.code, obj.stderr)
        return
      end

      local html_dir = ctx.cache:html_dir(next_slot)
      local resolved_html, anchor = doxygen.resolve_tag_target(ctx.tag_index, nil, filepath)
      local html_name = resolved_html or doxygen.get_html_name(bufnr)
      local html_path = vim.fs.joinpath(html_dir, html_name)

      if not util.is_file(html_path) then
        log.error("Generated HTML file not found: %s", html_path)
        finish_tier2_error("Generated HTML file not found: " .. html_path)
        return
      end

      if not ctx.is_opened then
        local prelive_opts = opts.prelive or {}
        local ok_go, url = pcall(prelive.go, html_dir, html_path, {
          watch = false,
          reload_mode = prelive_opts.reload_mode,
          morph_selector = prelive_opts.morph_selector,
          security = {
            allow_same_origin_frame = true,
            allow_svg_object = true,
          },
        })
        if not ok_go or type(url) ~= "string" or url == "" then
          local reason_msg = ok_go and "prelive.go returned empty URL" or tostring(url)
          log.error("prelive.go failed for %s: %s", html_dir, reason_msg)
          finish_tier2_error(reason_msg)
          return
        end
        ctx.cache:commit_slot(next_slot)
        ctx.cache:mark_built(bufnr, changedtick, content_hash, extra_key, next_slot)
        ctx.is_opened = true
        ctx.serve_key = html_dir
        ctx.serve_dir = html_dir
        sync.set_current(html_name)
      else
        local want_navigate = req.navigate == true
        if supports_set_root and ctx.serve_key and ctx.serve_dir ~= html_dir then
          local reload_flag = not want_navigate
          local ok_set, swapped = pcall(prelive.set_root, ctx.serve_key, html_dir, { reload = reload_flag })
          if not ok_set or not swapped then
            local reason_msg = ok_set and "prelive.set_root returned false" or tostring(swapped)
            log.error("prelive.set_root failed for %s -> %s: %s", tostring(ctx.serve_key), html_dir, reason_msg)
            finish_tier2_error(reason_msg)
            return
          end
          ctx.cache:commit_slot(next_slot)
          ctx.cache:mark_built(bufnr, changedtick, content_hash, extra_key, next_slot)
          ctx.serve_dir = html_dir
          if want_navigate then
            if type(prelive.broadcast) == "function" then
              sync.broadcast(ctx.serve_key, html_name, anchor)
            else
              prelive.reload(ctx.serve_key)
            end
          end
        else
          ctx.cache:commit_slot(next_slot)
          ctx.cache:mark_built(bufnr, changedtick, content_hash, extra_key, next_slot)
          if want_navigate and type(prelive.broadcast) == "function" and ctx.serve_key then
            local sent = sync.broadcast(ctx.serve_key, html_name, anchor)
            if not sent then
              prelive.reload(ctx.serve_key or html_dir)
            end
          else
            prelive.reload(ctx.serve_key or html_dir)
          end
        end
      end

      emit_user_event("DoxygenGenerateCompleted", {
        tier = 2,
        bufnr = bufnr,
        run_id = my_run,
        html = html_path,
      })

      ctx.state = M.STATE.IDLE

      if ctx.pending_req then
        local next_req = ctx.pending_req
        ctx.pending_req = nil
        start_tier2_build(next_req)
      end
    end)
  end)
end

--- Trigger a Tier 2 build respecting Single-Flight state machine
--- @param req { bufnr?: integer, force?: boolean, navigate?: boolean, opts?: DoxygenPreviewerOptions }
trigger_build = function(req)
  if ctx.state == M.STATE.STOPPING then
    return
  end

  stop_timer()

  if ctx.pending_req and ctx.pending_req.navigate and ctx.pending_req.bufnr == req.bufnr and req.navigate == nil then
    req = vim.tbl_extend("force", req, { navigate = true })
  end

  if ctx.state == M.STATE.RUNNING then
    ctx.pending_req = req
    ctx.state = M.STATE.CANCELING
    kill_proc(ctx.active_proc)
    return
  end

  if ctx.state == M.STATE.CANCELING then
    ctx.pending_req = req
    return
  end

  start_tier2_build(req)
end

--- Schedule a debounced build for live editing
--- @param bufnr integer
local function schedule_debounced_build(bufnr)
  if ctx.state == M.STATE.STOPPING or not ctx.opts then
    return
  end

  local live_opts = ctx.opts.live_update or {}
  local debounce_ms = live_opts.debounce_ms or 300

  stop_timer()

  if ctx.state == M.STATE.IDLE then
    ctx.state = M.STATE.DEBOUNCING
  end

  local my_session = ctx.session_id
  local timer = vim.uv.new_timer()
  ctx.debounce_timer = timer

  timer:start(debounce_ms, 0, function()
    vim.schedule(function()
      if my_session ~= ctx.session_id or ctx.state == M.STATE.STOPPING then
        return
      end
      stop_timer()
      trigger_build({ bufnr = bufnr, force = false })
    end)
  end)
end

--- Register or atomically swap Tier 1 base_html directory in prelive (without opening a browser tab)
--- @param base_html string
--- @param supports_set_root boolean
--- @return boolean ok
--- @return string? err
local function publish_base_html(base_html, supports_set_root)
  if not ctx.base_serve_key then
    local ok_go, url = pcall(prelive.go, base_html, nil, {
      watch = false,
      open = false,
      security = {
        allow_same_origin_frame = true,
        allow_svg_object = true,
      },
    })
    if not ok_go or type(url) ~= "string" or url == "" then
      return false, ok_go and "prelive.go returned empty URL for Tier 1 base" or tostring(url)
    end
    local tag_url = extract_base_tag_url(url)
    if not tag_url or tag_url == "" then
      return false, "Failed to extract Tier 1 base URL from prelive.go"
    end
    ctx.base_serve_key = base_html
    ctx.base_serve_dir = base_html
    ctx.base_serve_url = tag_url
    return true, nil
  end

  if supports_set_root and ctx.base_serve_dir ~= base_html then
    local ok_set, swapped = pcall(prelive.set_root, ctx.base_serve_key, base_html, { reload = false })
    if not ok_set or not swapped then
      return false, ok_set and "prelive.set_root failed for Tier 1 base" or tostring(swapped)
    end
    ctx.base_serve_dir = base_html
    return true, nil
  end

  ctx.base_serve_dir = base_html
  return true, nil
end

--- Start Tier 1 (background full-project + GENERATE_TAGFILE) build for hybrid mode
start_tier1_build = function()
  if not ctx.cache or not ctx.opts or ctx.opts.build_mode ~= "hybrid" then
    return
  end
  if ctx.tier1_state == "running" then
    return
  end

  ctx.tier1_pending = false

  local ok_dirs, dir_err = ctx.cache:ensure_dirs()
  if not ok_dirs then
    ctx.tier1_state = "error"
    log.error("Failed to create cache dirs for Tier 1: %s", tostring(dir_err))
    emit_user_event("DoxygenGenerateError", {
      tier = 1,
      bufnr = ctx.bufnr,
      reason = dir_err,
    })
    return
  end

  local supports_set_root = type(prelive.set_root) == "function"
  local next_base_slot = ctx.cache:next_base_slot((ctx.base_serve_key ~= nil) and supports_set_root)
  local base_dir = ctx.cache:base_dir(next_base_slot)
  local base_html = ctx.cache:base_html_dir(next_base_slot)
  local project_tag = ctx.cache:project_tag_path(next_base_slot)

  local cok, cerr = ctx.cache:clean_base_slot(next_base_slot)
  if not cok then
    ctx.tier1_state = "error"
    log.error("Failed to clean Tier 1 base slot %s: %s", next_base_slot, tostring(cerr))
    emit_user_event("DoxygenGenerateError", {
      tier = 1,
      bufnr = ctx.bufnr,
      reason = cerr,
    })
    return
  end

  local base_opts = doxygen.base_default_options(
    base_dir,
    project_tag,
    ctx.cwd,
    ctx.user_doxyfile_path ~= nil
  )
  local merged = doxygen.merge_options(base_opts, ctx.opts.doxygen.override_options)
  local wok, werr = doxygen.write_doxyfile(ctx.cache.paths.doxyfile_base, merged, ctx.user_doxyfile_path)
  if not wok then
    ctx.tier1_state = "error"
    log.warn("Failed to write Tier 1 Doxyfile: %s", tostring(werr))
    emit_user_event("DoxygenGenerateError", {
      tier = 1,
      bufnr = ctx.bufnr,
      reason = werr,
    })
    return
  end

  local my_session = ctx.session_id
  ctx.tier1_state = "running"

  emit_user_event("DoxygenGenerateStart", {
    tier = 1,
    bufnr = ctx.bufnr,
    slot = next_base_slot,
  })

  log.debug("Running background Tier 1 doxygen (project tagfile, slot=%s)...", next_base_slot)
  ctx.tier1_proc = doxygen.run_doxygen(ctx.opts.doxygen.cmd, ctx.cache.paths.doxyfile_base, ctx.cwd, function(obj)
    vim.schedule(function()
      on_session_proc_exit(my_session)

      if my_session ~= ctx.session_id or ctx.state == M.STATE.STOPPING then
        return
      end

      ctx.tier1_proc = nil

      local function maybe_rerun_tier1()
        if ctx.tier1_pending then
          ctx.tier1_pending = false
          start_tier1_build()
        end
      end

      if obj.code ~= 0 then
        ctx.tier1_state = "error"
        log.debug("Tier 1 doxygen exited with code %d: %s", obj.code, obj.stderr or "")
        emit_user_event("DoxygenGenerateError", {
          tier = 1,
          bufnr = ctx.bufnr,
          code = obj.code,
          stderr = obj.stderr,
        })
        maybe_rerun_tier1()
        return
      end

      local pub_ok, pub_err = publish_base_html(base_html, supports_set_root)
      if not pub_ok then
        ctx.tier1_state = "error"
        log.error("Failed to publish Tier 1 base HTML: %s", tostring(pub_err))
        emit_user_event("DoxygenGenerateError", {
          tier = 1,
          bufnr = ctx.bufnr,
          reason = pub_err,
        })
        maybe_rerun_tier1()
        return
      end

      ctx.cache:commit_base_slot(next_base_slot)
      ctx.tier1_state = "ready"
      ctx.tag_index = doxygen.parse_tagfile(project_tag)
      log.debug(
        "Tier 1 doxygen completed; tagfile loaded (slot=%s, base_url=%s).",
        next_base_slot,
        tostring(ctx.base_serve_url)
      )

      emit_user_event("DoxygenGenerateCompleted", {
        tier = 1,
        bufnr = ctx.bufnr,
        slot = next_base_slot,
      })

      -- Re-generate Tier 2 with TAGFILES pointing to prelive base_serve_url
      if ctx.cache and ctx.bufnr and vim.api.nvim_buf_is_valid(ctx.bufnr) then
        ctx.cache:invalidate()
        trigger_build({ bufnr = ctx.bufnr, force = true })
      end

      maybe_rerun_tier1()
    end)
  end)
end

--- Register session autocmds
--- @param opts DoxygenPreviewerOptions
local function setup_autocmds(opts)
  local group = vim.api.nvim_create_augroup(AUGROUP_NAME, { clear = true })

  local function is_tracked_buf(bufnr)
    return ctx.bufnr == bufnr
  end

  if opts.update_on_save then
    vim.api.nvim_create_autocmd("BufWritePost", {
      group = group,
      callback = function(args)
        if is_tracked_buf(args.buf) then
          trigger_build({ bufnr = args.buf, force = false })
          if opts.build_mode == "hybrid" then
            if ctx.tier1_state == "running" then
              ctx.tier1_pending = true
            else
              start_tier1_build()
            end
          end
        end
      end,
    })
  end

  if opts.live_update and opts.live_update.enabled then
    vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
      group = group,
      callback = function(args)
        if is_tracked_buf(args.buf) then
          schedule_debounced_build(args.buf)
        end
      end,
    })
  end

  if opts.follow_buffer then
    vim.api.nvim_create_autocmd("BufEnter", {
      group = group,
      callback = function(args)
        local bufnr = args.buf
        if bufnr == ctx.bufnr then
          return
        end
        local valid = util.validate_preview_buffer(bufnr)
        if not valid then
          return
        end
        local filepath = vim.api.nvim_buf_get_name(bufnr)
        if not is_in_project(filepath, ctx.cwd) then
          return
        end
        ctx.bufnr = bufnr
        trigger_build({ bufnr = bufnr, force = false, navigate = true })
      end,
    })
  end

  if opts.sync_cursor then
    vim.api.nvim_create_autocmd("CursorHold", {
      group = group,
      callback = function(args)
        if is_tracked_buf(args.buf) and ctx.serve_key then
          sync.sync_cursor({
            serve_key = ctx.serve_key,
            bufnr = args.buf,
            tag_index = ctx.tag_index,
          })
        end
      end,
    })
  end

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(args)
      if args.buf == ctx.bufnr then
        if not opts.follow_buffer then
          M.stop()
        else
          ctx.bufnr = nil
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      M.stop({ immediate_cleanup = true })
    end,
  })
end

--- Open preview for current buffer
--- @param opts? DoxygenPreviewerOptions
function M.open(opts)
  opts = config.get(opts)
  if vim.fn.executable(opts.doxygen.cmd) ~= 1 then
    log.error("%s is not executable", opts.doxygen.cmd)
    return
  end

  local bufnr = vim.api.nvim_get_current_buf()
  local valid, reason = util.validate_preview_buffer(bufnr)
  if not valid then
    log.error("%s", reason)
    return
  end

  -- Clean up any existing session before starting a new one
  if ctx.session_id > 0 and (ctx.cache ~= nil or ctx.active_proc ~= nil or ctx.tier1_proc ~= nil or ctx.serve_key ~= nil) then
    M.stop()
  end

  local filepath = vim.api.nvim_buf_get_name(bufnr)
  local user_doxyfile = doxygen.find_doxyfile(opts.doxygen.doxyfile_patterns, filepath)
  local user_doxyfile_path = user_doxyfile and vim.fs.joinpath(user_doxyfile.dir, user_doxyfile.match) or nil
  local preview_cwd = user_doxyfile and user_doxyfile.dir or opts.doxygen.fallback_cwd(bufnr)
  if not preview_cwd or preview_cwd == "" then
    preview_cwd = vim.fn.getcwd()
  end

  ctx.session_id = ctx.session_id + 1
  local session_tag = string.format("pid-%d-s%d", vim.fn.getpid(), ctx.session_id)
  local project_key = user_doxyfile_path or preview_cwd
  local cache = cache_mod.new(opts.tempdir, project_key, session_tag)

  ctx.state = M.STATE.IDLE
  ctx.opts = opts
  ctx.bufnr = bufnr
  ctx.cwd = preview_cwd
  ctx.user_doxyfile_path = user_doxyfile_path
  ctx.cache = cache
  ctx.tag_index = nil
  ctx.serve_key = nil
  ctx.serve_dir = nil
  ctx.base_serve_key = nil
  ctx.base_serve_dir = nil
  ctx.base_serve_url = nil
  ctx.is_opened = false
  ctx.pending_req = nil
  ctx.tier1_state = "idle"
  ctx.tier1_pending = false
  ctx.last_doxyfile = cache.paths.doxyfile_fast

  setup_autocmds(opts)

  -- Start Tier 2 immediately for fast initial preview
  trigger_build({ bufnr = bufnr, force = true, opts = opts })

  -- In hybrid mode, start Tier 1 in background to build project.tag
  if opts.build_mode == "hybrid" then
    start_tier1_build()
  end
end

--- Manually trigger an update for the active preview session
--- @param opts? DoxygenPreviewerOptions
function M.update(opts)
  opts = config.get(opts)
  if vim.fn.executable(opts.doxygen.cmd) ~= 1 then
    log.error("%s is not executable", opts.doxygen.cmd)
    return
  end

  if ctx.bufnr == nil or ctx.cache == nil then
    log.info("Buffer in preview does not exist.")
    return
  end

  ctx.opts = opts
  trigger_build({ bufnr = ctx.bufnr, force = true, opts = opts })
end

--- Stop preview session and perform complete cleanup
--- @param stop_opts? { immediate_cleanup?: boolean, cleanup_timeout_ms?: integer }
function M.stop(stop_opts)
  stop_opts = stop_opts or {}
  ctx.state = M.STATE.STOPPING

  local old_session = ctx.session_id
  ctx.session_id = ctx.session_id + 1

  stop_timer()
  clear_autocmds()

  local running_procs = 0
  if ctx.active_proc ~= nil then
    running_procs = running_procs + 1
  end
  if ctx.tier1_proc ~= nil then
    running_procs = running_procs + 1
  end

  local old_cache = ctx.cache
  local active_proc = ctx.active_proc
  local tier1_proc = ctx.tier1_proc

  -- Close only the directories registered by this plugin in prelive
  if type(prelive.close) == "function" then
    if ctx.serve_key then
      pcall(prelive.close, ctx.serve_key)
    end
    if ctx.base_serve_key then
      pcall(prelive.close, ctx.base_serve_key)
    end
  end

  ctx.active_proc = nil
  ctx.tier1_proc = nil
  ctx.pending_req = nil
  ctx.bufnr = nil
  ctx.cwd = nil
  ctx.user_doxyfile_path = nil
  ctx.cache = nil
  ctx.tag_index = nil
  ctx.serve_key = nil
  ctx.serve_dir = nil
  ctx.base_serve_key = nil
  ctx.base_serve_dir = nil
  ctx.base_serve_url = nil
  ctx.is_opened = false
  ctx.tier1_state = "idle"
  ctx.tier1_pending = false
  ctx.opts = nil

  diagnostics.clear()
  sync.reset()

  -- Schedule or immediately perform session cache cleanup
  if old_cache then
    if stop_opts.immediate_cleanup or running_procs == 0 then
      local ok, err = old_cache:cleanup_session()
      if not ok then
        log.warn("Failed to clean up session cache: %s", tostring(err))
      end
    else
      local timeout_ms = stop_opts.cleanup_timeout_ms or DEFAULT_CLEANUP_TIMEOUT_MS
      local timer = vim.uv.new_timer()
      pending_cleanups[old_session] = {
        cache = old_cache,
        remaining = running_procs,
        timer = timer,
        cleaned = false,
      }
      timer:start(timeout_ms, 0, function()
        vim.schedule(function()
          finish_session_cleanup(old_session)
        end)
      end)
    end
  end

  kill_proc(active_proc)
  kill_proc(tier1_proc)

  if stop_opts.immediate_cleanup then
    flush_all_pending_cleanups()
  end

  ctx.state = M.STATE.IDLE
end

--- Return current runner status
--- @return DoxygenPreviewerStatus
function M.status()
  return {
    state = ctx.state,
    session_id = ctx.session_id,
    run_id = ctx.run_id,
    bufnr = ctx.bufnr,
    cwd = ctx.cwd,
    build_mode = ctx.opts and ctx.opts.build_mode or nil,
    tier1_state = ctx.tier1_state,
    tier1_pending = ctx.tier1_pending,
    active_slot = ctx.cache and ctx.cache.active_slot or nil,
    active_base_slot = ctx.cache and ctx.cache.active_base_slot or nil,
    is_opened = ctx.is_opened,
    serve_key = ctx.serve_key,
    serve_dir = ctx.serve_dir,
    base_serve_key = ctx.base_serve_key,
    base_serve_dir = ctx.base_serve_dir,
    base_serve_url = ctx.base_serve_url,
    doxyfile = ctx.last_doxyfile,
    diagnostics_count = #diagnostics.get_items(),
  }
end

--- Return path to last generated temporary Doxyfile if any
--- @return string?
function M.get_last_doxyfile()
  return ctx.last_doxyfile
end

return M

-- vim:ts=2:sts=2:sw=2:et:
