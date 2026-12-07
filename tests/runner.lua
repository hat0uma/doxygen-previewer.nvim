-- Standalone headless Neovim test runner for doxygen-previewer.nvim
-- Usage: nvim --headless --clean -u NONE -c "luafile tests/runner.lua" -c "qa!"

vim.opt.rtp:prepend(".")

-- Minimal Neovim 0.10+ shims for older Neovim in sandbox/CI
if not pcall(vim.fn.stdpath, "log") then
  local orig_stdpath = vim.fn.stdpath
  vim.fn.stdpath = function(what)
    if what == "log" then
      return orig_stdpath("cache")
    end
    return orig_stdpath(what)
  end
end

if not vim.uv then
  vim.uv = vim.loop
end
if not vim.fs then
  vim.fs = {}
end
if not vim.fs.normalize then
  function vim.fs.normalize(path)
    if type(path) ~= "string" then
      return path
    end
    path = path:gsub("\\", "/")
    local is_abs = path:sub(1, 1) == "/"
    local parts = {}
    for seg in path:gmatch("[^/]+") do
      if seg == ".." then
        if #parts > 0 and parts[#parts] ~= ".." then
          table.remove(parts)
        elseif not is_abs then
          parts[#parts + 1] = ".."
        end
      elseif seg ~= "." and seg ~= "" then
        parts[#parts + 1] = seg
      end
    end
    local joined = table.concat(parts, "/")
    return is_abs and ("/" .. joined) or (joined == "" and "." or joined)
  end
end
if not vim.fs.joinpath then
  function vim.fs.joinpath(...)
    local args = { ... }
    local out = {}
    for i = 1, #args do
      local p = args[i]
      if type(p) == "string" and p ~= "" then
        if i > 1 then
          p = p:gsub("^/+", "")
        end
        p = p:gsub("/+$", "")
        if p ~= "" or i == 1 then
          out[#out + 1] = p
        end
      end
    end
    return table.concat(out, "/")
  end
end
if not vim.fs.dirname then
  function vim.fs.dirname(path)
    if type(path) ~= "string" or path == "" then
      return nil
    end
    local norm = path:gsub("/+$", "")
    local dir = norm:match("^(.*)/[^/]+$")
    if dir == "" then
      return "/"
    end
    return dir
  end
end
if not vim.fs.parents then
  function vim.fs.parents(start)
    local cur = start
    return function()
      if not cur or cur == "" or cur == "/" then
        return nil
      end
      local parent = vim.fs.dirname(cur)
      if not parent or parent == cur then
        cur = nil
        return nil
      end
      cur = parent
      return cur
    end
  end
end
if not vim.system then
  function vim.system(cmd, opts, on_exit)
    opts = opts or {}
    local stdout_chunks = {}
    local stderr_chunks = {}
    local job_id = vim.fn.jobstart(cmd, {
      cwd = opts.cwd,
      stdout_buffered = true,
      stderr_buffered = true,
      on_stdout = function(_, data)
        if data then
          for _, line in ipairs(data) do
            stdout_chunks[#stdout_chunks + 1] = line
          end
        end
      end,
      on_stderr = function(_, data)
        if data then
          for _, line in ipairs(data) do
            stderr_chunks[#stderr_chunks + 1] = line
          end
        end
      end,
      on_exit = function(_, code)
        local obj = {
          code = code,
          signal = 0,
          stdout = table.concat(stdout_chunks, "\n"),
          stderr = table.concat(stderr_chunks, "\n"),
        }
        if on_exit then
          on_exit(obj)
        end
      end,
    })
    return {
      pid = job_id,
      kill = function(_, _)
        pcall(vim.fn.jobstop, job_id)
      end,
    }
  end
end


-- Neovim 0.7.x shim: nvim_exec_autocmds did not accept `data` until 0.8
do
  local ok = pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "_TestProbe", data = { x = 1 } })
  if not ok then
    local orig_exec = vim.api.nvim_exec_autocmds
    local orig_create = vim.api.nvim_create_autocmd
    local last_data = {}
    vim.api.nvim_exec_autocmds = function(ev, opts)
      if type(opts) == "table" and opts.data ~= nil then
        local pat = opts.pattern or ""
        last_data[pat] = opts.data
        local copy = vim.tbl_extend("force", {}, opts)
        copy.data = nil
        local res = orig_exec(ev, copy)
        last_data[pat] = nil
        return res
      end
      return orig_exec(ev, opts)
    end
    vim.api.nvim_create_autocmd = function(ev, opts)
      if type(opts) == "table" and type(opts.callback) == "function" then
        local orig_cb = opts.callback
        local copy = vim.tbl_extend("force", {}, opts)
        copy.callback = function(args)
          if args and args.data == nil and args.match and last_data[args.match] ~= nil then
            args.data = last_data[args.match]
          end
          return orig_cb(args)
        end
        return orig_create(ev, copy)
      end
      return orig_create(ev, opts)
    end
  end
end

local passed = 0
local failed = 0
local errors = {}

local function run_test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    print("PASS: " .. name)
  else
    failed = failed + 1
    errors[#errors + 1] = { name = name, err = err }
    print("FAIL: " .. name)
    print(err)
  end
end

_G._DOXYGEN_TEST_RUN = run_test

dofile("tests/previewer_spec.lua")

print(string.format("\nTotal: %d passed, %d failed", passed, failed))
if failed > 0 then
  os.exit(1)
end
