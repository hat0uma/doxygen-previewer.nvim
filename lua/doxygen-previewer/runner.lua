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

--- @class DoxygenPreviewerStatus
--- @field state string
--- @field session_id integer
--- @field run_id integer
--- @field bufnr? integer
--- @field cwd? string
--- @field build_mode? string
--- @field tier1_state string
--- @field active_slot? string
--- @field serve_dir? string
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
  serve_dir = nil, --- @type string?
  is_opened = false,
  debounce_timer = nil, --- @type uv_timer_t?
  active_proc = nil, --- @type vim.SystemObj?
  pending_req = nil, --- @type table?
  tier1_proc = nil, --- @type vim.SystemObj?
  tier1_state = "idle",
  last_doxyfile = nil, --- @type string?
}

--- Safely emit a User autocmd event
--- @param pattern string
--- @param data? table
local function emit_user_event(pattern, data)
  pcall(vim.api.nvim_exec_autocmds, "User", {
    pattern = pattern,
    data = data,
  })
end

--- Stop and close debounce timer if present
local function stop_timer()
  if ctx.debounce_timer then
    local t = ctx.debounce_timer
    ctx.debounce_timer = nil
    pcall(function()
      if not t:is_closing() then
        t:stop()
        t:close()
      end
    end)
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

local start_tier2_build
local trigger_build

--- Launch Tier 2 (fast single-file + pair-file) build
--- @param req { bufnr: integer, force?: boolean, opts?: DoxygenPreviewerOptions }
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
  local content = util.get_buffer_content(bufnr)
  local changedtick = vim.api.nvim_buf_get_changedtick(bufnr)
  local content_hash = util.sha256(content)
  local has_tag = ctx.tier1_state == "ready" and util.is_file(ctx.cache.paths.project_tag)
  local extra_key = util.normalize_path(filepath) .. "|" .. (has_tag and "tag" or "notag")

  if not req.force and ctx.is_opened and ctx.cache:is_unchanged(bufnr, changedtick, content_hash, extra_key) then
    log.debug("Buffer unchanged (changedtick=%d), skipping doxygen build.", changedtick)
    ctx.state = M.STATE.IDLE
    return
  end

  local ok_dirs, dir_err = ctx.cache:ensure_dirs()
  if not ok_dirs then
    log.error("Failed to prepare cache directories: %s", tostring(dir_err))
    ctx.state = M.STATE.IDLE
    return
  end

  local supports_set_root = type(prelive.set_root) == "function"
  local next_slot = ctx.cache:next_slot(ctx.is_opened and supports_set_root)
  local output_dir = ctx.cache:overlay_dir(next_slot)

  -- Prepare unsaved live preview shadow file & filter script
  local live = doxygen.prepare_shadow_live_preview(ctx.cache, filepath, content)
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

  if has_tag then
    local fok, ferr =
      doxygen.create_filtered_tagfile(ctx.cache.paths.project_tag, ctx.cache.paths.filtered_tag, input_files)
    if fok then
      fast_opts["TAGFILES+="] = string.format("%s=../base/html", util.normalize_path(ctx.cache.paths.filtered_tag))
    else
      log.warn("Failed to create filtered tagfile: %s", tostring(ferr))
    end
  end

  local merged_opts = doxygen.merge_options(fast_opts, opts.doxygen.override_options)
  local wok, werr = doxygen.write_doxyfile(ctx.cache.paths.doxyfile_fast, merged_opts, ctx.user_doxyfile_path)
  if not wok then
    log.error("Failed to write fast Doxyfile: %s", tostring(werr))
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

      if obj.code ~= 0 then
        log.error("doxygen exited with code %d.", obj.code)
        emit_user_event("DoxygenGenerateError", {
          tier = 2,
          bufnr = bufnr,
          run_id = my_run,
          code = obj.code,
          stderr = obj.stderr,
        })
        ctx.state = M.STATE.IDLE
        if ctx.pending_req then
          local next_req = ctx.pending_req
          ctx.pending_req = nil
          start_tier2_build(next_req)
        end
        return
      end

      local prev_serve_dir = ctx.serve_dir
      local html_dir = ctx.cache:commit_slot(next_slot)
      ctx.cache:mark_built(bufnr, changedtick, content_hash, extra_key)

      local html_name = doxygen.resolve_html_name(bufnr, ctx.tag_index)
      local html_path = vim.fs.joinpath(html_dir, html_name)

      if not ctx.is_opened then
        ctx.is_opened = true
        ctx.serve_dir = html_dir
        local prelive_opts = opts.prelive or {}
        prelive.go(html_dir, html_path, {
          watch = false,
          reload_mode = prelive_opts.reload_mode,
          morph_selector = prelive_opts.morph_selector,
          security = {
            allow_same_origin_frame = true,
            allow_svg_object = true,
          },
        })
        sync.set_current(html_name)
      else
        if supports_set_root and prev_serve_dir and prev_serve_dir ~= html_dir then
          prelive.set_root(prev_serve_dir, html_dir, html_path)
          ctx.serve_dir = html_dir
        else
          prelive.reload(ctx.serve_dir or html_dir)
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
--- @param req { bufnr?: integer, force?: boolean, opts?: DoxygenPreviewerOptions }
trigger_build = function(req)
  if ctx.state == M.STATE.STOPPING then
    return
  end

  stop_timer()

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

--- Start Tier 1 (background full-project + GENERATE_TAGFILE) build for hybrid mode
local function start_tier1_build()
  if not ctx.cache or not ctx.opts or ctx.opts.build_mode ~= "hybrid" then
    return
  end

  local ok_dirs, dir_err = ctx.cache:ensure_dirs()
  if not ok_dirs then
    log.warn("Failed to create cache dirs for Tier 1: %s", tostring(dir_err))
    return
  end

  local base_opts = doxygen.base_default_options(
    ctx.cache.paths.base_dir,
    ctx.cache.paths.project_tag,
    ctx.cwd,
    ctx.user_doxyfile_path ~= nil
  )
  local merged = doxygen.merge_options(base_opts, ctx.opts.doxygen.override_options)
  local wok, werr = doxygen.write_doxyfile(ctx.cache.paths.doxyfile_base, merged, ctx.user_doxyfile_path)
  if not wok then
    log.warn("Failed to write Tier 1 Doxyfile: %s", tostring(werr))
    return
  end

  local my_session = ctx.session_id
  ctx.tier1_state = "running"

  emit_user_event("DoxygenGenerateStart", {
    tier = 1,
    bufnr = ctx.bufnr,
  })

  log.debug("Running background Tier 1 doxygen (project tagfile)...")
  ctx.tier1_proc = doxygen.run_doxygen(ctx.opts.doxygen.cmd, ctx.cache.paths.doxyfile_base, ctx.cwd, function(obj)
    vim.schedule(function()
      if my_session ~= ctx.session_id or ctx.state == M.STATE.STOPPING then
        return
      end

      ctx.tier1_proc = nil

      if obj.code ~= 0 then
        ctx.tier1_state = "error"
        log.debug("Tier 1 doxygen exited with code %d: %s", obj.code, obj.stderr or "")
        emit_user_event("DoxygenGenerateError", {
          tier = 1,
          bufnr = ctx.bufnr,
          code = obj.code,
          stderr = obj.stderr,
        })
        return
      end

      ctx.tier1_state = "ready"
      ctx.tag_index = doxygen.parse_tagfile(ctx.cache.paths.project_tag)
      log.debug("Tier 1 doxygen completed; tagfile loaded.")

      emit_user_event("DoxygenGenerateCompleted", {
        tier = 1,
        bufnr = ctx.bufnr,
      })

      -- Re-generate Tier 2 with TAGFILES now available
      if ctx.cache and ctx.bufnr and vim.api.nvim_buf_is_valid(ctx.bufnr) then
        ctx.cache:invalidate()
        trigger_build({ bufnr = ctx.bufnr, force = true })
      end
    end)
  end)
end

--- Register session autocmds
--- @param opts DoxygenPreviewerOptions
local function setup_autocmds(opts)
  local group = vim.api.nvim_create_augroup(AUGROUP_NAME, { clear = true })

  local function is_tracked_buf(bufnr)
    if ctx.bufnr == bufnr then
      return true
    end
    return false
  end

  if opts.update_on_save then
    vim.api.nvim_create_autocmd("BufWritePost", {
      group = group,
      callback = function(args)
        if is_tracked_buf(args.buf) then
          trigger_build({ bufnr = args.buf, force = false })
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
        ctx.bufnr = bufnr
        if opts.sync_cursor and ctx.serve_dir then
          sync.sync_buffer({
            serve_dir = ctx.serve_dir,
            bufnr = bufnr,
            tag_index = ctx.tag_index,
          })
        end
        trigger_build({ bufnr = bufnr, force = false })
      end,
    })
  end

  if opts.sync_cursor then
    vim.api.nvim_create_autocmd("CursorHold", {
      group = group,
      callback = function(args)
        if is_tracked_buf(args.buf) and ctx.serve_dir then
          sync.sync_cursor({
            serve_dir = ctx.serve_dir,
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
      M.stop()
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
  if ctx.session_id > 0 and (ctx.cache ~= nil or ctx.active_proc ~= nil or ctx.tier1_proc ~= nil) then
    M.stop()
  end

  local filepath = vim.api.nvim_buf_get_name(bufnr)
  local user_doxyfile = doxygen.find_doxyfile(opts.doxygen.doxyfile_patterns, filepath)
  local user_doxyfile_path = user_doxyfile and vim.fs.joinpath(user_doxyfile.dir, user_doxyfile.match) or nil
  local preview_cwd = user_doxyfile and user_doxyfile.dir or opts.doxygen.fallback_cwd(bufnr)
  if not preview_cwd or preview_cwd == "" then
    preview_cwd = vim.fn.getcwd()
  end

  local project_key = user_doxyfile_path or preview_cwd
  local cache = cache_mod.new(opts.tempdir, project_key)

  ctx.session_id = ctx.session_id + 1
  ctx.state = M.STATE.IDLE
  ctx.opts = opts
  ctx.bufnr = bufnr
  ctx.cwd = preview_cwd
  ctx.user_doxyfile_path = user_doxyfile_path
  ctx.cache = cache
  ctx.tag_index = nil
  ctx.serve_dir = nil
  ctx.is_opened = false
  ctx.pending_req = nil
  ctx.tier1_state = "idle"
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
function M.stop()
  ctx.state = M.STATE.STOPPING
  ctx.session_id = ctx.session_id + 1

  stop_timer()
  clear_autocmds()

  kill_proc(ctx.active_proc)
  kill_proc(ctx.tier1_proc)

  ctx.active_proc = nil
  ctx.tier1_proc = nil
  ctx.pending_req = nil
  ctx.bufnr = nil
  ctx.cwd = nil
  ctx.user_doxyfile_path = nil
  ctx.cache = nil
  ctx.tag_index = nil
  ctx.serve_dir = nil
  ctx.is_opened = false
  ctx.tier1_state = "idle"
  ctx.opts = nil

  diagnostics.clear()
  sync.reset()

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
    active_slot = ctx.cache and ctx.cache.active_slot or nil,
    serve_dir = ctx.serve_dir,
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
