-- Redirect mouse-wheel scrolling into the Claude pane instead of letting it
-- scroll whatever window happens to be under the cursor.
--
-- Scrolling over the Claude terminal window while it isn't the focused window
-- in terminal-mode makes Neovim page the terminal BUFFER's scrollback (normal
-- vim behaviour: the wheel scrolls the window under the mouse). But Claude is a
-- live TUI on the alternate screen, so that paging fights its own redraws and
-- produces broken-looking scrolling. Fix: the instant a scroll tick lands over
-- the Claude window, jump focus there and enter terminal-mode BEFORE the tick
-- is processed, so it lands on the live program instead of the scrollback. Once
-- scrolling stops (debounce), return focus/mode to wherever they were.
--
-- Whole thing is pure Neovim/Lua, since "the Claude pane" is just a
-- terminal-buffer window inside this one process, not an external
-- terminal-multiplexer pane.
--
-- One platform can't take that path at all. On Windows 10, the ConPTY that
-- Neovim's :terminal runs its job on keeps a program's mouse-mode request to
-- itself and swallows mouse reports written to its input. Neovim therefore
-- never learns Claude wants the wheel, and has no way to hand it a tick: a
-- "forwarded" one just pages the (empty) alternate-screen scrollback and drops
-- the pane out of terminal-mode. Keys do get through, so there the wheel is
-- translated into Claude's own scroll keys and typed at its job directly -- no
-- focus or mode change needed. (Windows 11's ConPTY passes mouse mode through,
-- so it takes the normal path.)

local M = {}

local api = vim.api
local uv = vim.uv

local DEBOUNCE_MS = 300

local function wheel_needs_keys()
  if vim.fn.has('win32') == 0 then
    return false
  end
  local build = tonumber((uv.os_uname().release or ''):match('^%d+%.%d+%.(%d+)'))
  return build ~= nil and build < 22000
end

local KEY_SCROLL = wheel_needs_keys()

-- Exposed for baseline.termselect, which stands in for Claude's mouse
-- selection on the same platform.
M.mouse_blocked = KEY_SCROLL

-- Claude's fullscreen renderer scrolls by LINE only on the wheel itself (its
-- scroll:lineUp / scroll:lineDown actions have no default key), but
-- ~/.claude/keybindings.json can bind those actions to keys. True when it
-- binds them to Ctrl+Shift+Up / Ctrl+Shift+Down -- the chord typed below.
local function line_keys_bound()
  local f = io.open(vim.fn.expand('~/.claude/keybindings.json'), 'r')
  if not f then
    return false
  end
  local text = f:read('*a')
  f:close()
  return text:find('"ctrl%+shift%+up"%s*:%s*"scroll:lineUp"') ~= nil
    and text:find('"ctrl%+shift%+down"%s*:%s*"scroll:lineDown"') ~= nil
end

-- What one wheel tick types at Claude, and the minimum gap between ticks.
-- With the line bindings in place: Ctrl+Shift+Up/Down, a few lines per tick,
-- every tick -- the same feel as a real wheel. Without them: PageUp/PageDown,
-- which are always bound but move half a screen, so a fast spin or touchpad
-- flick (dozens of ticks) is rate-limited. Horizontal ticks have no key
-- equivalent and are dropped either way.
local LINES_PER_TICK = 3
local SCROLL_KEYS, KEY_INTERVAL_MS
if KEY_SCROLL and line_keys_bound() then
  SCROLL_KEYS = {
    ['<ScrollWheelUp>'] = ('\27[1;6A'):rep(LINES_PER_TICK),
    ['<ScrollWheelDown>'] = ('\27[1;6B'):rep(LINES_PER_TICK),
  }
  KEY_INTERVAL_MS = 0
else
  SCROLL_KEYS = {
    ['<ScrollWheelUp>'] = '\27[5~',
    ['<ScrollWheelDown>'] = '\27[6~',
  }
  KEY_INTERVAL_MS = 60
end
local last_key = 0

local state = nil -- {win, mode, cwin} saved prior focus/mode, while a redirect is active
local timer = nil

-- The Claude terminal window in the current tabpage, found by the window-local
-- tag baseline.layout sets when it creates the pane. NOT inferred from the
-- buffer name: open_terminal() spawns a plain shell and TYPES the claude
-- command into it afterwards, so the terminal buffer's name is permanently
-- "...:/bin/zsh" (or whatever $SHELL is) -- it never contains "claude".
local function claude_win()
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local ok, tagged = pcall(api.nvim_win_get_var, win, 'is_claude_pane')
    if ok and tagged then
      return win
    end
  end
  return nil
end

-- Exposed so other modules (panetabs' click router) can single out the Claude
-- pane specifically, without duplicating the window-tag lookup.
M.claude_win = claude_win

local function stop_timer()
  if timer then
    timer:stop()
    pcall(function()
      timer:close()
    end)
    timer = nil
  end
end

-- Fires once scrolling has stopped (no ticks for DEBOUNCE_MS). Restores the
-- saved window/mode, unless the user already navigated away from the Claude
-- window themselves in the meantime -- in that case leave them where they are
-- rather than yanking focus back.
local function restore()
  stop_timer()
  local s = state
  state = nil
  if not s then
    return
  end
  if api.nvim_get_current_win() ~= s.cwin then
    return
  end
  if api.nvim_win_is_valid(s.win) then
    api.nvim_set_current_win(s.win)
    if s.mode == 'i' or s.mode == 't' then
      vim.cmd('startinsert')
    end
  end
end

local function arm_timer()
  if timer then
    timer:stop()
  else
    timer = uv.new_timer()
  end
  timer:start(DEBOUNCE_MS, 0, vim.schedule_wrap(restore))
end

-- <expr> handler for a scroll key. Returns the key unchanged for the common
-- case (already on the Claude window, in terminal-mode -- native scrolling
-- proceeds untouched), or swallows it once per gesture while a deferred
-- focus-switch + resend happens (win/buf changes are blocked by textlock inside
-- an <expr> mapping, same constraint panetabs.lua's click router works around).
local function on_scroll(key)
  local cwin = claude_win()
  if not cwin then
    return key
  end
  local mp = vim.fn.getmousepos()
  if mp.winid ~= cwin then
    return key
  end

  if KEY_SCROLL then
    local seq = SCROLL_KEYS[key]
    local now = uv.now()
    if seq and now - last_key >= KEY_INTERVAL_MS then
      last_key = now
      local job = vim.b[api.nvim_win_get_buf(cwin)].terminal_job_id
      if job then
        pcall(api.nvim_chan_send, job, seq)
      end
    end
    return '' -- swallow: the native tick would only knock the pane out of terminal-mode
  end

  arm_timer()

  if api.nvim_get_current_win() == cwin and vim.fn.mode() == 't' then
    return key -- already there: fast path, no redirect needed
  end

  if not state then
    state = { win = api.nvim_get_current_win(), mode = vim.fn.mode(), cwin = cwin }
    local termkey = api.nvim_replace_termcodes(key, true, true, true)
    vim.schedule(function()
      if api.nvim_win_is_valid(cwin) then
        api.nvim_set_current_win(cwin)
        vim.cmd('startinsert')
        api.nvim_feedkeys(termkey, 'n', false)
      end
    end)
  end
  return '' -- swallow: the deferred switch above resends this tick (or the next one lands post-switch)
end

function M.setup()
  for _, key in ipairs({ '<ScrollWheelUp>', '<ScrollWheelDown>', '<ScrollWheelLeft>', '<ScrollWheelRight>' }) do
    vim.keymap.set({ 'n', 'v', 'i', 't' }, key, function()
      return on_scroll(key)
    end, { expr = true, desc = 'Redirect scroll into Claude pane' })
  end
end

return M
