local run_test = assert(_G._DOXYGEN_TEST_RUN, "Must be executed via tests/runner.lua")

local _tmp_seq = 0
local _tmp_root = vim.fs.joinpath(vim.fn.getcwd(), ".test_tmp_" .. tostring(vim.fn.getpid()))
local function make_tmp()
  _tmp_seq = _tmp_seq + 1
  local d = vim.fs.joinpath(_tmp_root, tostring(_tmp_seq))
  vim.fn.mkdir(d, "p")
  return d
end


--- Helper: create a fresh mock prelive module and inject into package.loaded
--- @param opts? { legacy?: boolean, go_ok?: boolean, set_root_ok?: boolean, broadcast_ok?: boolean }
local function install_mock_prelive(opts)
  opts = opts or {}
  local state = {
    go_calls = {},
    set_root_calls = {},
    reload_calls = {},
    broadcast_calls = {},
    close_calls = {},
    timeline = {},
    served = {},
    next_id = 1,
    go_ok = opts.go_ok ~= false,
    set_root_ok = opts.set_root_ok ~= false,
    broadcast_ok = opts.broadcast_ok ~= false,
  }

  local mock = {
    _state = state,
    go = function(dir, file, go_opts)
      state.go_calls[#state.go_calls + 1] = { dir = dir, file = file, opts = go_opts }
      state.timeline[#state.timeline + 1] = { type = "go", dir = dir, file = file, opts = go_opts }
      if not state.go_ok then
        return nil
      end
      local id = state.served[dir]
      if not id then
        id = state.next_id
        state.next_id = state.next_id + 1
        state.served[dir] = id
      end
      return string.format("http://127.0.0.1:2255/static/%d/", id)
    end,
    reload = function(dir)
      state.reload_calls[#state.reload_calls + 1] = dir
      state.timeline[#state.timeline + 1] = { type = "reload", dir = dir }
    end,
    close = function(dir)
      state.close_calls[#state.close_calls + 1] = dir
      state.timeline[#state.timeline + 1] = { type = "close", dir = dir }
      state.served[dir] = nil
    end,
  }

  if not opts.legacy then
    mock.set_root = function(key_dir, new_serve_dir, set_opts)
      state.set_root_calls[#state.set_root_calls + 1] = {
        key_dir = key_dir,
        new_serve_dir = new_serve_dir,
        opts = set_opts,
      }
      state.timeline[#state.timeline + 1] = {
        type = "set_root",
        key_dir = key_dir,
        new_serve_dir = new_serve_dir,
        opts = set_opts,
      }
      if not state.served[key_dir] then
        return false
      end
      return state.set_root_ok
    end
    mock.broadcast = function(dir, event, data)
      state.broadcast_calls[#state.broadcast_calls + 1] = {
        dir = dir,
        event = event,
        data = data,
      }
      state.timeline[#state.timeline + 1] = {
        type = "broadcast",
        dir = dir,
        event = event,
        data = data,
      }
      return state.broadcast_ok
    end
  end

  package.loaded["prelive"] = mock
  package.loaded["doxygen-previewer.runner"] = nil
  package.loaded["doxygen-previewer.sync"] = nil
  package.loaded["doxygen-previewer.commands"] = nil
  package.loaded["doxygen-previewer"] = nil
  return mock, state
end

--- Helper: create a mock doxygen shell script
local function create_mock_doxygen(dir, opts)
  opts = opts or {}
  vim.fn.mkdir(dir, "p")
  local delay = opts.delay or "0"
  local tier1_delay = opts.tier1_delay or "0"
  local trap_delay = opts.trap_delay or "0"
  local script_path = vim.fs.joinpath(dir, "mock_doxygen.sh")
  local log_path = vim.fs.joinpath(dir, "doxygen_invocations.log")
  local f = assert(io.open(script_path, "w"))
  f:write(string.format(
    [[#!/bin/sh
DOXYFILE="$1"
echo "$DOXYFILE" >> "%s"
if [ "%s" != "0" ]; then
  trap 'sleep "%s"; exit 143' TERM
fi
if [ "%s" != "0" ]; then
  sleep "%s" &
  wait $!
fi
TAGFILE=$(grep -E '^GENERATE_TAGFILE[ 	]*=' "$DOXYFILE" | tail -n1 | sed 's/^GENERATE_TAGFILE[ 	]*=[ 	]*//; s/^"//; s/"$//')
if [ -n "$TAGFILE" ] && [ "%s" != "0" ]; then
  sleep "%s" &
  wait $!
fi
OUTDIR=$(grep -E '^OUTPUT_DIRECTORY[ 	]*=' "$DOXYFILE" | tail -n1 | sed 's/^OUTPUT_DIRECTORY[ 	]*=[ 	]*//; s/^"//; s/"$//')
mkdir -p "$OUTDIR/html"
echo "<html><body><div id=\"doc-content\">ok</div></body></html>" > "$OUTDIR/html/index.html"
for name in foo_8cpp.html bar_8cpp.html baz_8cpp.html unsaved_8hpp.html; do
  echo "<html><body><div id=\"doc-content\">$name</div></body></html>" > "$OUTDIR/html/$name"
done
if [ -n "$TAGFILE" ]; then
  mkdir -p "$(dirname "$TAGFILE")"
  cat > "$TAGFILE" <<'XML'
<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
<tagfile>
  <compound kind="file">
    <name>foo.cpp</name>
    <path>src/</path>
    <filename>foo_8cpp.html</filename>
    <member kind="function">
      <type>void</type>
      <name>MyFunc</name>
      <anchorfile>foo_8cpp.html</anchorfile>
      <anchor>a12345</anchor>
    </member>
  </compound>
</tagfile>
XML
fi
exit 0
]],
    log_path,
    trap_delay,
    trap_delay,
    delay,
    delay,
    tier1_delay,
    tier1_delay
  ))
  f:close()
  vim.fn.setfperm(script_path, "rwxr-xr-x")
  return script_path, log_path
end

local function write_file(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

local function read_file(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

-- 1 & 2. prelive.set_root() args, lookup key preservation, and A -> B -> A double-buffer switching
run_test("1-2. prelive.set_root() args ({ reload = true }), serve_key preservation, and A -> B -> A swap", function()
  local _, pstate = install_mock_prelive()
  local tmp = make_tmp()
  local mock_doxy = create_mock_doxygen(tmp)
  local src = vim.fs.joinpath(tmp, "proj/src/foo.cpp")
  write_file(src, "/// v1\nvoid foo() {}\n")

  local doxy = require("doxygen-previewer")
  doxy.setup({
    tempdir = vim.fs.joinpath(tmp, "cache"),
    doxygen = { cmd = mock_doxy },
    build_mode = "fast",
    live_update = { enabled = false },
    diagnostics = { enabled = false },
  })

  vim.cmd("edit " .. vim.fn.fnameescape(src))
  local completed = 0
  local aug = vim.api.nvim_create_augroup("test_swap", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = aug,
    pattern = "DoxygenGenerateCompleted",
    callback = function()
      completed = completed + 1
    end,
  })

  -- Build 1: initial open -> Slot A
  doxy.open()
  assert(vim.wait(3000, function() return completed >= 1 end, 20), "Build 1 timed out")
  local st1 = doxy.status()
  assert(st1.active_slot == "a", "Expected initial slot a, got " .. tostring(st1.active_slot))
  local key_a = st1.serve_key
  assert(key_a == st1.serve_dir, "Initial serve_key must equal serve_dir")

  -- Build 2: update -> Slot B
  doxy.update()
  assert(vim.wait(3000, function() return completed >= 2 end, 20), "Build 2 timed out")
  local st2 = doxy.status()
  assert(st2.active_slot == "b", "Expected slot b, got " .. tostring(st2.active_slot))
  assert(st2.serve_key == key_a, "serve_key must remain constant across swaps")
  assert(st2.serve_dir ~= key_a, "serve_dir must point to slot b")
  assert(#pstate.set_root_calls == 1, "Expected 1 set_root call")
  assert(pstate.set_root_calls[1].key_dir == key_a, "set_root arg1 must be serve_key")
  assert(pstate.set_root_calls[1].new_serve_dir == st2.serve_dir, "set_root arg2 must be slot b html_dir")
  assert(type(pstate.set_root_calls[1].opts) == "table" and pstate.set_root_calls[1].opts.reload == true,
    "set_root arg3 must be { reload = true }")

  -- Build 3: update -> Slot A (A -> B -> A)
  doxy.update()
  assert(vim.wait(3000, function() return completed >= 3 end, 20), "Build 3 timed out")
  local st3 = doxy.status()
  assert(st3.active_slot == "a", "Expected slot a on 3rd build, got " .. tostring(st3.active_slot))
  assert(st3.serve_key == key_a, "serve_key must remain key_a on A->B->A")
  assert(st3.serve_dir == key_a, "serve_dir should return to slot a")
  assert(#pstate.set_root_calls == 2, "Expected 2 set_root calls")
  assert(pstate.set_root_calls[2].key_dir == key_a, "2nd set_root arg1 must still be key_a")
  assert(pstate.set_root_calls[2].new_serve_dir == key_a, "2nd set_root arg2 must be slot a")

  -- Stop must call prelive.close(key_a) and clean session dir
  local session_root = vim.fs.dirname(vim.fs.dirname(key_a))
  doxy.stop()
  assert(#pstate.close_calls == 1 and pstate.close_calls[1] == key_a, "M.stop() must call prelive.close(serve_key)")
  assert(vim.uv.fs_stat(session_root) == nil, "M.stop() must clean up session cache/shadow dir")
  vim.api.nvim_del_augroup_by_id(aug)
end)

-- 3. navigate / anchor event payload compatibility and broadcast failure retry
run_test("3. sync.broadcast uses { path, anchor } for navigate and retries on failure", function()
  local mock, pstate = install_mock_prelive({ broadcast_ok = false })
  local sync = require("doxygen-previewer.sync")
  sync.reset()

  -- First attempt fails -> must return false and NOT poison last_sent
  local ok1 = sync.broadcast("/serve/key", "foo_8cpp.html", "a1")
  assert(ok1 == false, "Expected false when prelive.broadcast returns false")
  assert(#pstate.broadcast_calls == 1)
  assert(pstate.broadcast_calls[1].event == "navigate")
  assert(pstate.broadcast_calls[1].data.path == "foo_8cpp.html", "navigate payload must use 'path'")
  assert(pstate.broadcast_calls[1].data.file == nil, "navigate payload must not use legacy 'file'")
  assert(pstate.broadcast_calls[1].data.anchor == "a1")

  -- Second attempt with same target succeeds now that broadcast_ok = true
  pstate.broadcast_ok = true
  local ok2 = sync.broadcast("/serve/key", "foo_8cpp.html", "a1")
  assert(ok2 == true, "Retry after failure must succeed")
  assert(#pstate.broadcast_calls == 2)

  -- Same page, new anchor -> event = "anchor"
  local ok3 = sync.broadcast("/serve/key", "foo_8cpp.html", "a2")
  assert(ok3 == true)
  assert(pstate.broadcast_calls[3].event == "anchor")
  assert(pstate.broadcast_calls[3].data.anchor == "a2")
  assert(mock ~= nil)
end)

-- 4. Multi-buffer cache invalidation (foo -> bar -> baz -> foo must NOT falsely hit cache)
run_test("4. cache does not falsely hit after foo -> bar -> baz -> foo buffer switches", function()
  local cache_mod = require("doxygen-previewer.cache")
  local tmp = make_tmp()
  local c = cache_mod.new(tmp, "/proj", "test-s1")
  assert(c:ensure_dirs())

  -- foo -> slot a
  c:clean_slot("a")
  c:commit_slot("a")
  c:mark_built(1, 10, "hash_foo", "foo|notag", "a")
  assert(c:is_unchanged(1, 10, function() error("should not hash when changedtick matches") end, "foo|notag") == true)

  -- bar -> slot b
  c:clean_slot("b")
  c:commit_slot("b")
  c:mark_built(2, 20, "hash_bar", "bar|notag", "b")

  -- baz -> slot a (overwrites foo!)
  c:clean_slot("a")
  c:commit_slot("a")
  c:mark_built(3, 30, "hash_baz", "baz|notag", "a")

  -- back to foo -> must NOT hit cache!
  local hit = c:is_unchanged(1, 10, "hash_foo", "foo|notag")
  assert(hit == false, "Returning to foo after slot overwrite must not falsely hit cache")
end)

-- 5 & 6. Edit while building (cancel-and-restart) and Stop while building -> Open
run_test("5-6. cancel-and-restart during build and Stop -> Open recovery", function()
  install_mock_prelive()
  local tmp = make_tmp()
  local mock_doxy = create_mock_doxygen(tmp, { delay = "0.25" })
  local src = vim.fs.joinpath(tmp, "proj/src/foo.cpp")
  write_file(src, "/// v1\nvoid foo() {}\n")

  local doxy = require("doxygen-previewer")
  doxy.setup({
    tempdir = vim.fs.joinpath(tmp, "cache"),
    doxygen = { cmd = mock_doxy },
    build_mode = "fast",
    live_update = { enabled = false },
    diagnostics = { enabled = false },
  })

  vim.cmd("edit " .. vim.fn.fnameescape(src))
  local completed = 0
  local aug = vim.api.nvim_create_augroup("test_cancel", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = aug,
    pattern = "DoxygenGenerateCompleted",
    callback = function()
      completed = completed + 1
    end,
  })

  doxy.open()
  assert(doxy.status().state == "RUNNING", "Should be RUNNING right after open")

  -- Trigger update while RUNNING -> enters CANCELING, then restarts and completes once
  doxy.update()
  assert(doxy.status().state == "CANCELING", "Should transition to CANCELING")
  assert(vim.wait(4000, function() return completed >= 1 and doxy.status().state == "IDLE" end, 20),
    "Pending build after cancel did not complete")

  -- Stop while RUNNING -> then Open again cleanly
  doxy.update()
  assert(doxy.status().state == "RUNNING")
  doxy.stop()
  assert(doxy.status().state == "IDLE")

  local before = completed
  doxy.open()
  assert(vim.wait(4000, function() return completed > before and doxy.status().state == "IDLE" end, 20),
    "Re-open after stop during build failed")
  doxy.stop()
  vim.api.nvim_del_augroup_by_id(aug)
end)

-- 7. BufEnter to a different project buffer is ignored
run_test("7. follow_buffer ignores BufEnter for files outside active project cwd", function()
  install_mock_prelive()
  local tmp = make_tmp()
  local mock_doxy = create_mock_doxygen(tmp)
  local proj_a_doxy = vim.fs.joinpath(tmp, "proj_a/Doxyfile")
  local proj_a_file = vim.fs.joinpath(tmp, "proj_a/src/foo.cpp")
  local proj_b_file = vim.fs.joinpath(tmp, "proj_b/src/bar.cpp")
  write_file(proj_a_doxy, "PROJECT_NAME = ProjA\n")
  write_file(proj_a_file, "/// A\nvoid a() {}\n")
  write_file(proj_b_file, "/// B\nvoid b() {}\n")

  local doxy = require("doxygen-previewer")
  doxy.setup({
    tempdir = vim.fs.joinpath(tmp, "cache"),
    doxygen = { cmd = mock_doxy },
    build_mode = "fast",
    follow_buffer = true,
    live_update = { enabled = false },
    diagnostics = { enabled = false },
  })

  vim.cmd("edit " .. vim.fn.fnameescape(proj_a_file))
  local buf_a = vim.api.nvim_get_current_buf()
  local completed = 0
  local aug = vim.api.nvim_create_augroup("test_proj_guard", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = aug,
    pattern = "DoxygenGenerateCompleted",
    callback = function()
      completed = completed + 1
    end,
  })

  doxy.open()
  assert(vim.wait(3000, function() return completed >= 1 end, 20), "Initial open timed out")

  -- Switch to a buffer in another project
  vim.cmd("edit " .. vim.fn.fnameescape(proj_b_file))
  vim.wait(200)
  assert(doxy.status().bufnr == buf_a, "Cross-project BufEnter must not hijack ctx.bufnr")
  assert(completed == 1, "Cross-project BufEnter must not trigger rebuild")

  doxy.stop()
  vim.api.nvim_del_augroup_by_id(aug)
end)

-- 8. Hybrid Tier 1 registers base_html in prelive and passes its /static/<id> URL to TAGFILES
run_test("8. Tier 1 registers base_html in prelive and wires /static/<id> URL into TAGFILES", function()
  local _, pstate = install_mock_prelive()
  local tmp = make_tmp()
  local mock_doxy = create_mock_doxygen(tmp)
  local src = vim.fs.joinpath(tmp, "proj/src/foo.cpp")
  write_file(src, "/// hybrid\nvoid MyFunc() {}\n")

  local doxy = require("doxygen-previewer")
  doxy.setup({
    tempdir = vim.fs.joinpath(tmp, "cache"),
    doxygen = { cmd = mock_doxy },
    build_mode = "hybrid",
    live_update = { enabled = false },
    diagnostics = { enabled = false },
  })

  vim.cmd("edit " .. vim.fn.fnameescape(src))
  local tier1_done = false
  local tier2_after_tier1 = false
  local aug = vim.api.nvim_create_augroup("test_hybrid", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = aug,
    pattern = "DoxygenGenerateCompleted",
    callback = function(ev)
      if ev.data and ev.data.tier == 1 then
        tier1_done = true
      elseif ev.data and ev.data.tier == 2 and tier1_done then
        tier2_after_tier1 = true
      end
    end,
  })

  doxy.open()
  assert(vim.wait(4000, function() return tier1_done and tier2_after_tier1 end, 20),
    "Hybrid Tier 1 -> Tier 2 rebuild did not complete")

  local st = doxy.status()
  assert(st.base_serve_url and st.base_serve_url:match("^/static/%d+$"),
    "Expected base_serve_url like /static/<id>, got " .. tostring(st.base_serve_url))

  local fast_doxyfile = read_file(st.doxyfile)
  assert(fast_doxyfile and fast_doxyfile:find("TAGFILES +=", 1, true), "TAGFILES+= missing in fast Doxyfile")
  assert(fast_doxyfile:find("=" .. st.base_serve_url, 1, true),
    "TAGFILES must point to prelive base_serve_url, got:\n" .. tostring(fast_doxyfile))
  assert(not fast_doxyfile:find("../base/html", 1, true), "Must not use broken ../base/html traversal path")

  -- Stop must close BOTH overlay serve_key and base_serve_key
  doxy.stop()
  assert(#pstate.close_calls == 2, "M.stop() must close both overlay and base prelive directories")
  vim.api.nvim_del_augroup_by_id(aug)
end)

-- 9 & 10. Unsaved buffer preview & Windows paths with spaces quoting
run_test("9-10. unsaved buffer shadow fallback and Windows space-path quoting in FILTER_PATTERNS", function()
  local cache_mod = require("doxygen-previewer.cache")
  local doxygen = require("doxygen-previewer.doxygen")
  local tmp = make_tmp()
  local cache = cache_mod.new(tmp .. "/dir with spaces", "/proj with spaces", "win-s1")
  assert(cache:ensure_dirs())

  -- Unsaved new file (not on disk) -> exists_on_disk = false
  local unsaved_path = vim.fs.joinpath(tmp, "proj/src/unsaved.hpp")
  local live_new, err_new = doxygen.prepare_shadow_live_preview(cache, unsaved_path, "/// unsaved\nint x;\n", false)
  assert(live_new and not err_new, "Expected shadow live preview for unsaved file")
  assert(live_new.exists_on_disk == false)
  assert(read_file(live_new.shadow_path) == "/// unsaved\nint x;\n")

  -- Existing file on Windows with spaces -> quoted nvim & filter script paths
  local existing = vim.fs.joinpath(tmp, "my project/my file.hpp")
  write_file(existing, "/// on disk\n")
  local live_win, err_win = doxygen.prepare_shadow_live_preview(cache, existing, "/// unsaved edit\n", true)
  assert(live_win and not err_win, "Expected Windows filter pattern")
  assert(live_win.exists_on_disk == true)
  assert(live_win.filter_pattern:find('\\"--headless', 1, true) == nil)
  assert(live_win.filter_pattern:find('\\" --headless --clean -u NONE -l \\"', 1, true) ~= nil,
    "Windows nvim and filter_script must be quoted in FILTER_PATTERNS: " .. tostring(live_win.filter_pattern))
end)

-- 11. Backward compatibility with older prelive.nvim (no set_root / no broadcast)
run_test("11. backward compatibility with older prelive.nvim lacking set_root and broadcast", function()
  local _, pstate = install_mock_prelive({ legacy = true })
  local tmp = make_tmp()
  local mock_doxy = create_mock_doxygen(tmp)
  local src = vim.fs.joinpath(tmp, "proj/src/foo.cpp")
  write_file(src, "/// legacy\nvoid foo() {}\n")

  local doxy = require("doxygen-previewer")
  doxy.setup({
    tempdir = vim.fs.joinpath(tmp, "cache"),
    doxygen = { cmd = mock_doxy },
    build_mode = "fast",
    live_update = { enabled = false },
    diagnostics = { enabled = false },
  })

  vim.cmd("edit " .. vim.fn.fnameescape(src))
  local completed = 0
  local aug = vim.api.nvim_create_augroup("test_legacy", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = aug,
    pattern = "DoxygenGenerateCompleted",
    callback = function()
      completed = completed + 1
    end,
  })

  doxy.open()
  assert(vim.wait(3000, function() return completed >= 1 end, 20))
  doxy.update()
  assert(vim.wait(3000, function() return completed >= 2 end, 20))

  assert(#pstate.go_calls == 1, "Legacy prelive.go should be called once")
  assert(#pstate.reload_calls == 1, "Legacy prelive.reload should be used on update")
  assert(doxy.status().active_slot == "a", "Legacy mode should reuse slot a")

  local sync = require("doxygen-previewer.sync")
  assert(sync.broadcast(doxy.status().serve_key, "foo_8cpp.html", "a1") == false,
    "sync.broadcast must return false gracefully on legacy prelive")

  doxy.stop()
  vim.api.nvim_del_augroup_by_id(aug)
end)

-- 12. BufEnter to unbuilt file: do NOT navigate before build; build -> set_root({ reload = false }) -> navigate
run_test("12. BufEnter waits for build, then calls set_root({ reload = false }) before navigate", function()
  local _, pstate = install_mock_prelive()
  local tmp = make_tmp()
  local mock_doxy = create_mock_doxygen(tmp, { delay = "0.15" })
  local doxyfile = vim.fs.joinpath(tmp, "proj/Doxyfile")
  local foo_src = vim.fs.joinpath(tmp, "proj/src/foo.cpp")
  local bar_src = vim.fs.joinpath(tmp, "proj/src/bar.cpp")
  write_file(doxyfile, "PROJECT_NAME = NavTest\n")
  write_file(foo_src, "/// foo\nvoid foo() {}\n")
  write_file(bar_src, "/// bar\nvoid bar() {}\n")

  local doxy = require("doxygen-previewer")
  doxy.setup({
    tempdir = vim.fs.joinpath(tmp, "cache"),
    doxygen = { cmd = mock_doxy },
    build_mode = "fast",
    follow_buffer = true,
    sync_cursor = true,
    live_update = { enabled = false },
    diagnostics = { enabled = false },
  })

  vim.cmd("edit " .. vim.fn.fnameescape(foo_src))
  local completed = 0
  local aug = vim.api.nvim_create_augroup("test_bufenter_nav", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = aug,
    pattern = "DoxygenGenerateCompleted",
    callback = function()
      completed = completed + 1
    end,
  })

  doxy.open()
  assert(vim.wait(3000, function() return completed >= 1 and doxy.status().state == "IDLE" end, 20),
    "Initial foo.cpp build timed out")
  assert(#pstate.broadcast_calls == 0, "No navigate broadcast expected on initial open")

  local timeline_before = #pstate.timeline
  vim.cmd("edit " .. vim.fn.fnameescape(bar_src))

  -- Immediately after BufEnter while build is still RUNNING, no navigate broadcast may have fired yet
  assert(doxy.status().state == "RUNNING", "BufEnter should start Tier 2 build for bar.cpp")
  assert(#pstate.broadcast_calls == 0, "Must NOT broadcast navigate before bar.cpp HTML is built")

  assert(vim.wait(3000, function() return completed >= 2 and doxy.status().state == "IDLE" end, 20),
    "bar.cpp build after BufEnter timed out")

  -- Verify strict ordering: set_root({ reload = false }) -> broadcast("navigate", { path = "bar_8cpp.html" })
  assert(#pstate.set_root_calls == 1, "Expected 1 set_root call after BufEnter build")
  assert(pstate.set_root_calls[1].opts and pstate.set_root_calls[1].opts.reload == false,
    "set_root on buffer navigation must pass { reload = false }")
  assert(#pstate.broadcast_calls == 1, "Expected 1 navigate broadcast after set_root")
  assert(pstate.broadcast_calls[1].event == "navigate", "Expected navigate event")
  assert(pstate.broadcast_calls[1].data.path == "bar_8cpp.html",
    "Expected navigate path bar_8cpp.html, got " .. tostring(pstate.broadcast_calls[1].data.path))

  local ev1 = pstate.timeline[timeline_before + 1]
  local ev2 = pstate.timeline[timeline_before + 2]
  assert(ev1 and ev1.type == "set_root", "First prelive call after build must be set_root")
  assert(ev2 and ev2.type == "broadcast" and ev2.event == "navigate",
    "Second prelive call after build must be navigate broadcast")

  doxy.stop()
  vim.api.nvim_del_augroup_by_id(aug)
end)

-- 13. prelive.go() failure leaves is_opened=false and recovers cleanly on next open()
run_test("13. prelive.go() failure emits error without setting is_opened and recovers on next open()", function()
  local _, pstate = install_mock_prelive({ go_ok = false })
  local tmp = make_tmp()
  local mock_doxy = create_mock_doxygen(tmp)
  local src = vim.fs.joinpath(tmp, "proj/src/foo.cpp")
  write_file(src, "/// retry\nvoid foo() {}\n")

  local doxy = require("doxygen-previewer")
  doxy.setup({
    tempdir = vim.fs.joinpath(tmp, "cache"),
    doxygen = { cmd = mock_doxy },
    build_mode = "fast",
    live_update = { enabled = false },
    diagnostics = { enabled = false },
  })

  vim.cmd("edit " .. vim.fn.fnameescape(src))
  local completed = 0
  local errors = 0
  local aug = vim.api.nvim_create_augroup("test_go_fail", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = aug,
    pattern = "DoxygenGenerateCompleted",
    callback = function()
      completed = completed + 1
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = aug,
    pattern = "DoxygenGenerateError",
    callback = function()
      errors = errors + 1
    end,
  })

  doxy.open()
  assert(vim.wait(3000, function() return errors >= 1 and doxy.status().state == "IDLE" end, 20),
    "Expected DoxygenGenerateError when prelive.go() fails")
  assert(completed == 0, "DoxygenGenerateCompleted must NOT fire when prelive.go() fails")

  local st_fail = doxy.status()
  assert(st_fail.is_opened == false, "is_opened must remain false after prelive.go() failure")
  assert(st_fail.serve_key == nil, "serve_key must remain nil after prelive.go() failure")
  assert(st_fail.serve_dir == nil, "serve_dir must remain nil after prelive.go() failure")
  assert(st_fail.active_slot == nil, "active_slot must remain nil after prelive.go() failure")

  -- Re-enable prelive.go() and retry open()
  pstate.go_ok = true
  doxy.open()
  assert(vim.wait(3000, function() return completed >= 1 and doxy.status().state == "IDLE" end, 20),
    "Retry open() after prelive.go() failure did not recover")

  local st_ok = doxy.status()
  assert(st_ok.is_opened == true, "is_opened must be true after recovery")
  assert(st_ok.serve_key ~= nil and st_ok.active_slot == "a", "serve_key and active_slot must be set after recovery")

  -- Also verify set_root() failure emits DoxygenGenerateError and keeps active slot unchanged
  pstate.set_root_ok = false
  local err_before = errors
  local comp_before = completed
  doxy.update()
  assert(vim.wait(3000, function() return errors > err_before and doxy.status().state == "IDLE" end, 20),
    "Expected DoxygenGenerateError when prelive.set_root() fails")
  assert(completed == comp_before, "DoxygenGenerateCompleted must NOT fire when set_root() fails")
  assert(doxy.status().active_slot == "a", "active_slot must stay on slot a when set_root() fails")

  doxy.stop()
  vim.api.nvim_del_augroup_by_id(aug)
end)

-- 14. Tier 1 double-buffering swap & tier1_pending rerun on BufWritePost during Tier 1
run_test("14. Tier 1 double-buffers base_a/base_b and reruns via tier1_pending on save during Tier 1", function()
  local _, pstate = install_mock_prelive()
  local tmp = make_tmp()
  local mock_doxy = create_mock_doxygen(tmp, { tier1_delay = "0.2" })
  local src = vim.fs.joinpath(tmp, "proj/src/foo.cpp")
  write_file(src, "/// hybrid v1\nvoid MyFunc() {}\n")

  local doxy = require("doxygen-previewer")
  doxy.setup({
    tempdir = vim.fs.joinpath(tmp, "cache"),
    doxygen = { cmd = mock_doxy },
    build_mode = "hybrid",
    update_on_save = true,
    live_update = { enabled = false },
    diagnostics = { enabled = false },
  })

  vim.cmd("edit " .. vim.fn.fnameescape(src))
  local tier1_slots = {}
  local aug = vim.api.nvim_create_augroup("test_tier1_db", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = aug,
    pattern = "DoxygenGenerateCompleted",
    callback = function(ev)
      if ev.data and ev.data.tier == 1 then
        tier1_slots[#tier1_slots + 1] = ev.data.slot
      end
    end,
  })

  doxy.open()
  assert(doxy.status().tier1_state == "running", "Tier 1 should be running after open in hybrid mode")

  -- Save buffer while Tier 1 #1 is still running -> sets tier1_pending = true
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "/// hybrid v2", "void MyFunc() {}" })
  vim.cmd("silent write")
  assert(doxy.status().tier1_pending == true, "BufWritePost during Tier 1 must set tier1_pending = true")

  -- Wait for both Tier 1 #1 (base_a) and auto-triggered Tier 1 #2 (base_b) to complete
  assert(vim.wait(5000, function() return #tier1_slots >= 2 and doxy.status().tier1_state == "ready" end, 20),
    "Expected 2 Tier 1 builds (initial + tier1_pending rerun), got " .. tostring(#tier1_slots))

  assert(tier1_slots[1] == "a", "First Tier 1 build must commit base slot a")
  assert(tier1_slots[2] == "b", "Second Tier 1 build must commit base slot b")

  local st = doxy.status()
  assert(st.active_base_slot == "b", "Expected active_base_slot == b, got " .. tostring(st.active_base_slot))
  assert(st.tier1_pending == false, "tier1_pending must be cleared after rerun")
  assert(st.base_serve_key ~= nil and st.base_serve_key:find("base_a", 1, true) ~= nil,
    "base_serve_key must remain base_a/html")
  assert(st.base_serve_dir ~= nil and st.base_serve_dir:find("base_b", 1, true) ~= nil,
    "base_serve_dir must switch to base_b/html")

  -- Verify prelive.set_root(base_serve_key, base_b/html, { reload = false }) was called
  local found_base_swap = false
  for _, call in ipairs(pstate.set_root_calls) do
    if call.key_dir == st.base_serve_key and call.new_serve_dir == st.base_serve_dir then
      assert(call.opts and call.opts.reload == false, "Tier 1 set_root must pass { reload = false }")
      found_base_swap = true
    end
  end
  assert(found_base_swap, "Expected atomic prelive.set_root swap for Tier 1 base_a -> base_b")

  doxy.stop()
  vim.api.nvim_del_augroup_by_id(aug)
end)

-- 15. clean_slot deletion failure propagation in cache.lua and runner.lua
run_test("15. clean_slot deletion failure propagates error and stops runner safely", function()
  install_mock_prelive()
  local cache_mod = require("doxygen-previewer.cache")
  local tmp = make_tmp()
  local c = cache_mod.new(tmp, "/proj-fail", "clean-s1")
  assert(c:ensure_dirs())

  local orig_rm = vim.fs.rm
  local ok_test, test_err = pcall(function()
    vim.fs.rm = function()
      error("EACCES: simulated permission denied")
    end

    local ok_slot, err_slot = c:clean_slot("a")
    assert(ok_slot == false, "clean_slot must return false on deletion failure")
    assert(type(err_slot) == "string" and err_slot:find("EACCES", 1, true) ~= nil,
      "clean_slot must propagate deletion error, got: " .. tostring(err_slot))

    local ok_base, err_base = c:clean_base_slot("a")
    assert(ok_base == false, "clean_base_slot must return false on deletion failure")
    assert(type(err_base) == "string" and err_base:find("EACCES", 1, true) ~= nil,
      "clean_base_slot must propagate deletion error, got: " .. tostring(err_base))

    -- Runner integration: open() must emit DoxygenGenerateError and return to IDLE without spawning doxygen
    local mock_doxy, log_path = create_mock_doxygen(tmp)
    local src = vim.fs.joinpath(tmp, "proj/src/foo.cpp")
    write_file(src, "/// clean fail\nvoid foo() {}\n")

    local doxy = require("doxygen-previewer")
    doxy.setup({
      tempdir = vim.fs.joinpath(tmp, "cache"),
      doxygen = { cmd = mock_doxy },
      build_mode = "fast",
      live_update = { enabled = false },
      diagnostics = { enabled = false },
    })

    vim.cmd("edit " .. vim.fn.fnameescape(src))
    local err_ev = nil
    local aug = vim.api.nvim_create_augroup("test_clean_fail", { clear = true })
    vim.api.nvim_create_autocmd("User", {
      group = aug,
      pattern = "DoxygenGenerateError",
      callback = function(ev)
        err_ev = ev.data
      end,
    })

    doxy.open()
    assert(err_ev ~= nil, "Runner must emit DoxygenGenerateError when clean_slot fails")
    assert(doxy.status().state == "IDLE", "Runner must stay IDLE when clean_slot fails")
    assert(vim.uv.fs_stat(log_path) == nil, "Doxygen must not be spawned when clean_slot fails")

    vim.api.nvim_del_augroup_by_id(aug)
    vim.fs.rm = orig_rm
    doxy.stop()
  end)
  vim.fs.rm = orig_rm
  assert(ok_test, test_err)
end)

-- 16. stop() defers session cache cleanup until killed process exits (and supports immediate_cleanup)
run_test("16. stop() waits for running process exit before deleting session cache", function()
  install_mock_prelive()
  local tmp = make_tmp()
  local mock_doxy = create_mock_doxygen(tmp, { delay = "1.0", trap_delay = "0.2" })
  local src = vim.fs.joinpath(tmp, "proj/src/foo.cpp")
  write_file(src, "/// stop wait\nvoid foo() {}\n")

  local doxy = require("doxygen-previewer")
  doxy.setup({
    tempdir = vim.fs.joinpath(tmp, "cache"),
    doxygen = { cmd = mock_doxy },
    build_mode = "fast",
    live_update = { enabled = false },
    diagnostics = { enabled = false },
  })

  vim.cmd("edit " .. vim.fn.fnameescape(src))
  doxy.open()
  assert(doxy.status().state == "RUNNING", "Build should be RUNNING")

  -- Allow the shell script a brief moment to install its SIGTERM trap
  vim.wait(80)
  local session_root = vim.fs.dirname(doxy.status().doxyfile)
  assert(vim.uv.fs_stat(session_root) ~= nil, "Session cache root must exist while running")

  doxy.stop()
  assert(doxy.status().state == "IDLE", "stop() must transition runner to IDLE immediately")
  -- Process trapped SIGTERM for 0.2s, so session_root must still exist right after stop()
  assert(vim.uv.fs_stat(session_root) ~= nil,
    "stop() must defer session cache deletion until killed process exits")

  -- Once process exits, deferred cleanup must remove session_root
  assert(vim.wait(3000, function() return vim.uv.fs_stat(session_root) == nil end, 20),
    "Deferred session cache cleanup did not run after process exit")

  -- Verify immediate_cleanup = true removes cache synchronously without waiting
  doxy.open()
  vim.wait(80)
  local session_root_2 = vim.fs.dirname(doxy.status().doxyfile)
  assert(vim.uv.fs_stat(session_root_2) ~= nil)
  doxy.stop({ immediate_cleanup = true })
  assert(vim.uv.fs_stat(session_root_2) == nil,
    "stop({ immediate_cleanup = true }) must delete session cache immediately")
end)

vim.fn.delete(_tmp_root, "rf")
