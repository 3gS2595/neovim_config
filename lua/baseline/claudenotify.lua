-- Windows toast when a Claude session running in one of nvim's terminals
-- finishes its turn or asks you something -- but only when you're NOT looking.
--
-- Driven from outside: scripts/claude_notify.mjs is a Claude Code hook (see
-- ~/.claude/settings.json) that reaches this nvim through $NVIM and calls
-- M.on_hook. Nothing here runs at startup; the first hook loads the module.
--
-- "Looking" means all of:
--   1. the Claude terminal that fired is shown in nvim's current tabpage;
--   2. the window in the OS foreground belongs to the terminal hosting nvim
--      (it is one of nvim's ancestor processes -- a second WezTerm window is
--      a different process and doesn't count);
--   3. under WezTerm, nvim's pane is that window's focused pane (another tab
--      or split being focused means you're elsewhere).
-- Anything else gets a toast. When a check can't be made (no LuaJIT, the
-- wezterm cli fails, the terminal can't be identified) it errs toward
-- "looking", so a broken check stays quiet rather than toasting at you.

local M = {}

local root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2))))
M.toast_script = vim.fs.joinpath(root, 'scripts', 'toast.ps1')

-- A question and the permission prompt for the same moment can arrive back to
-- back; one toast per session within this window.
M.dedupe_ms = 3000
local last_toast = {}

-- The terminal buffer whose job is an ancestor of `pid` (the hook process).
local function terminal_buf_of(pid)
  local jobs = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].buftype == 'terminal' then
      local jp = vim.b[b].terminal_job_pid
      if jp then
        jobs[jp] = b
      end
    end
  end
  for _ = 1, 32 do
    if jobs[pid] then
      return jobs[pid]
    end
    local ok, info = pcall(vim.api.nvim_get_proc, pid)
    if not ok or not info or not info.ppid or info.ppid == 0 or info.ppid == pid then
      return nil
    end
    pid = info.ppid
  end
end

local function shown_in_current_tab(buf)
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(w) == buf then
      return true
    end
  end
  return false
end

-- pid of the process owning the OS foreground window, or nil if unknown.
local user32
function M.foreground_pid()
  if user32 == nil then
    user32 = false
    local ok, ffi = pcall(require, 'ffi')
    if ok and jit and jit.os == 'Windows' then
      -- Separate cdefs: a redefinition (module reload, or another plugin got
      -- there first) only fails its own line.
      pcall(ffi.cdef, 'void* GetForegroundWindow(void);')
      pcall(ffi.cdef, 'unsigned long GetWindowThreadProcessId(void* hwnd, unsigned long* pid);')
      local lok, lib = pcall(ffi.load, 'user32')
      if lok then
        user32 = { ffi = ffi, lib = lib }
      end
    end
  end
  if not user32 then
    return nil
  end
  local hwnd = user32.lib.GetForegroundWindow()
  if hwnd == nil then
    return 0 -- no foreground window (e.g. the screen is locked)
  end
  local out = user32.ffi.new('unsigned long[1]')
  user32.lib.GetWindowThreadProcessId(hwnd, out)
  return tonumber(out[0])
end

-- Is `pid` nvim itself or one of its ancestors (the terminal hosting it)?
local function hosts_nvim(pid)
  local p = vim.fn.getpid()
  for _ = 1, 32 do
    if p == pid then
      return true
    end
    local ok, info = pcall(vim.api.nvim_get_proc, p)
    if not ok or not info or not info.ppid or info.ppid == 0 or info.ppid == p then
      return false
    end
    p = info.ppid
  end
  return false
end

-- Calls back with false when WezTerm says another pane of the foreground
-- window has focus; true otherwise (not WezTerm, or the cli failed).
function M.wezterm_pane_focused(fg, cb)
  local pane = tonumber(vim.env.WEZTERM_PANE or '')
  if not pane or vim.fn.executable('wezterm') ~= 1 then
    return cb(true)
  end
  vim.system({ 'wezterm', 'cli', 'list-clients', '--format', 'json' }, { text = true }, function(r)
    local focused = true
    if r.code == 0 then
      local ok, clients = pcall(vim.json.decode, r.stdout)
      if ok and type(clients) == 'table' then
        for _, c in ipairs(clients) do
          if c.pid == fg and type(c.focused_pane_id) == 'number' then
            focused = c.focused_pane_id == pane
          end
        end
      end
    end
    vim.schedule(function()
      cb(focused)
    end)
  end)
end

-- Show a toast via scripts/toast.ps1. Toasts sharing a tag replace each other.
function M.show(title, body, tag)
  -- Text goes through the environment, not argv: PowerShell 5.1 mangles
  -- embedded quotes in arguments.
  vim.system({
    'powershell.exe', '-NoLogo', '-NoProfile', '-NonInteractive',
    '-ExecutionPolicy', 'Bypass', '-File', M.toast_script,
  }, {
    env = { CLAUDE_TOAST = vim.json.encode({ title = title, body = body, tag = tag }) },
  })
end

function M.toast(ev)
  local key = (ev.session or '') ~= '' and ev.session or tostring(ev.buf)
  local now = vim.uv.now()
  if last_toast[key] and now - last_toast[key] < M.dedupe_ms then
    return
  end
  last_toast[key] = now
  local title = ev.title
  if (ev.project or '') ~= '' then
    title = title .. ' \u{b7} ' .. ev.project
  end
  -- One tag per session: its newest toast replaces the previous one in the
  -- Action Center instead of piling up.
  M.show(title, ev.body or '', (key:gsub('[^%w]', '')):sub(1, 32))
end

function M.decide(ev)
  if ev.buf and vim.api.nvim_buf_is_valid(ev.buf) and not shown_in_current_tab(ev.buf) then
    return M.toast(ev)
  end
  local fg = M.foreground_pid()
  if not fg then
    return
  end
  if not hosts_nvim(fg) then
    return M.toast(ev)
  end
  M.wezterm_pane_focused(fg, function(focused)
    if not focused then
      M.toast(ev)
    end
  end)
end

-- Entry point for scripts/claude_notify.mjs. Resolve the terminal now, while
-- the hook process is alive and blocked on this reply; decide afterwards.
function M.on_hook(ev)
  ev.buf = terminal_buf_of(tonumber(ev.pid) or 0)
  vim.schedule(function()
    M.decide(ev)
  end)
  return true
end

return M
