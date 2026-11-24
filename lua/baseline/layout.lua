-- Default startup layout: a full-height tree column on the left, a code column
-- (code view over its terminal) in the middle, and a full-height Claude column
-- on the right.
--
--   +-----------+-----------+-----------+
--   | +portrait |           |           |
--   | (top)     | code view |           |
--   | file tree |  (top)    |  claude   |
--   | (full     |           | (right,   |
--   |  height)  +-----------+  full     |
--   |           | terminal  |  height)  |
--   |           | (under    |           |
--   |           |  code)    |           |
--   +-----------+-----------+-----------+
--
-- The terminal under the code view starts COLLAPSED (M.START_BOTTOM_COLLAPSED):
-- the code view opens at the column's full height, and the pane is one click
-- on its handle away (its splash renders when it first opens). The handles
-- (baseline.sidebar) can also fold the tree column and then the whole code
-- column away, leaving Claude as the only pane.
--
-- Built on VimEnter, but only for a bare `nvim` (no file arguments) so it does
-- not hijack `nvim <file>`, git commit editors, pagers, etc. When files are
-- passed we fall back to opening the tree on the side (the previous behaviour).

local M = {}

local splash = require('baseline.splash')

-- Fixed default width for the file-tree column. nvim-tree's adaptive_size is off
-- (see plugins/editor.lua) and we no longer size the column to its content, so the
-- tree keeps this width and never resizes itself. editor.lua reads M.TREE_WIDTH so
-- there's a single source of truth.
M.TREE_WIDTH = 22

-- Fixed default width for the Claude column. Optimal reading line length is
-- 50-75 characters (~66 ideal); 80 terminal columns leaves Claude Code its few
-- columns of borders/margins and lands its text inside that band.
M.CLAUDE_WIDTH = 80

-- The narrowest the code column may start at before panels yield instead:
-- granting the tree column its fixed width must not squish the code view below
-- this, or the tree starts collapsed and the code view takes the full left area.
M.MIN_CODE_WIDTH = 80

-- Whether the terminal under the code view starts collapsed to its handle.
-- false brings back the old rule: open, unless the code column is too narrow
-- for the splash to render in it without wrapping.
M.START_BOTTOM_COLLAPSED = true

-- Remembered window handles and the sizes computed at startup, so :LayoutReset can
-- restore the startup proportions on demand. Populated by fit_layout_to_fastfetch.
-- Manual border drags overlay their own snapshot on top (claude_frac / tree_w /
-- bottom_h, via snapshot_sizes), which apply_sizes prefers over the startup
-- values -- so an OS-window resize restores YOUR latest proportions, and only
-- :LayoutReset drops back to the startup defaults.
local layout_state = nil

-- vim.uv.now() deadline before which the WinResized watcher must NOT snapshot:
-- apply_sizes sets it so the resize cascade it fires itself (possibly clamped on
-- a small screen) is never mistaken for a manual drag.
local suppress_until = 0

-- True while baseline.sidebar has the tree column collapsed to its sliver. While
-- set, layout must not restore the tree width on an OS-window resize (apply_sizes)
-- nor persist the sliver as the remembered width (snapshot_sizes) -- sidebar owns
-- the width and keeps the real expanded value to animate back to.
local tree_collapsed = false

-- Called by baseline.sidebar when it collapses/expands the tree column.
function M.set_tree_collapsed(v)
  tree_collapsed = v and true or false
end

-- Same, for the bottom terminal pane (height collapse).
local bottom_collapsed = false
function M.set_bottom_collapsed(v)
  bottom_collapsed = v and true or false
end

-- The splash render still owed to a bottom terminal that started collapsed: a
-- function that types it, or nil when nothing is owed. See M.bottom_opened.
local pending_splash = nil

-- Called by baseline.sidebar each time the bottom terminal has finished easing
-- open. The first time, that is the moment to render the splash a collapsed
-- start held back (fit_layout_to_fastfetch explains why it can't go in sooner).
function M.bottom_opened()
  local render = pending_splash
  pending_splash = nil
  if render then
    render()
  end
end

-- Same, for the whole code column: while it is collapsed the Claude pane spans
-- the screen, which is neither a width to restore on an OS-window resize
-- (apply_sizes) nor a proportion to remember (snapshot_sizes).
local code_collapsed = false
function M.set_code_collapsed(v)
  code_collapsed = v and true or false
end

-- baseline.sidebar re-creates the tree column window when it expands from a full
-- collapse, so the old handle is stale -- point layout_state at the new one so
-- OS-resize width restore keeps working.
function M.set_treecol(win)
  if layout_state and win and vim.api.nvim_win_is_valid(win) then
    layout_state.treecol = win
  end
end

-- Same for the bottom terminal, which baseline.sidebar closes on collapse and
-- re-splits on expand (its window handle changes). Keeps splash_win()/apply_sizes
-- pointing at the live pane.
function M.set_bottom(win)
  if layout_state and win and vim.api.nvim_win_is_valid(win) then
    layout_state.bottom = win
  end
end

-- Pin the tree column to the fixed default width, bounded only by the terminal's
-- OWN total width (never by the splash's measured width) -- that's the whole
-- point of a fixed width: it must not shrink just because the splash logo happens
-- to be narrow. Exposed standalone (not folded into apply_sizes) so build() can
-- pin it immediately, synchronously, rather than waiting on the async fastfetch
-- measurement that drives the rest of apply_sizes.
local function apply_tree_width(treecol, width)
  if treecol and vim.api.nvim_win_is_valid(treecol) then
    pcall(vim.api.nvim_win_set_width, treecol, math.max(12, math.min(vim.o.columns - 20, width or M.TREE_WIDTH)))
  end
end

-- Snapshot the panes' CURRENT sizes as the proportions future OS-window resizes
-- restore: Claude as a fraction of the total width (a dragged 60% stays 60% on
-- the new screen), the tree column and bottom terminal in absolute cells (they
-- are content-sized, so "30 cols" / "14 rows" is the intent, not a share).
-- Called only for manual border drags -- apply_sizes suppresses the watcher for
-- its own cascades -- so until you drag something, the startup rule (left area
-- at the fastfetch-fitted width, Claude absorbing the rest) stays in force.
local function snapshot_sizes()
  local s = layout_state
  if not s then return end
  if vim.api.nvim_win_is_valid(s.claude) and not code_collapsed then
    s.claude_frac = vim.api.nvim_win_get_width(s.claude) / vim.o.columns
  end
  if s.treecol and vim.api.nvim_win_is_valid(s.treecol) and not tree_collapsed then
    s.tree_w = vim.api.nvim_win_get_width(s.treecol)
  end
  if vim.api.nvim_win_is_valid(s.bottom) and not bottom_collapsed then
    s.bottom_h = vim.api.nvim_win_get_height(s.bottom)
  end
  s.snap_cols, s.snap_lines = vim.o.columns, vim.o.lines
end

-- Apply the startup pane sizes from layout_state: Claude sits at its fixed
-- reading width, the tree column is the fixed default width, and the bottom
-- terminal is the splash height; the left area absorbs everything else. Used
-- both on first build and by :LayoutReset.
local function apply_sizes()
  local s = layout_state
  if not s then return end
  -- While the code column is collapsed Claude is the only pane: there is no
  -- left area to share the width with, so leave it spanning the screen.
  if vim.api.nvim_win_is_valid(s.claude) and not code_collapsed then
    -- A manual-drag snapshot takes precedence: Claude keeps its dragged SHARE of
    -- the screen (clamped so the left area keeps its 20-col minimum). Without
    -- one, the startup rule applies: Claude holds its fixed reading width and
    -- the left area absorbs the whole width change.
    local w
    if s.claude_frac then
      w = math.min(vim.o.columns - 20, math.floor(vim.o.columns * s.claude_frac + 0.5))
    else
      w = math.min(vim.o.columns - 20, M.CLAUDE_WIDTH)
    end
    pcall(vim.api.nvim_win_set_width, s.claude, math.max(1, w))
  end
  -- While the tree column is collapsed, baseline.sidebar holds it at its sliver
  -- width; leave it alone so an OS-window resize doesn't pop it back open.
  if not tree_collapsed then
    apply_tree_width(s.treecol, s.tree_w)
  end
  if vim.api.nvim_win_is_valid(s.bottom) and not bottom_collapsed then
    -- The height (startup fit, or your dragged bottom_h) was chosen at SOME
    -- screen size; re-clamp against the current vim.o.lines so a shrunken OS
    -- window doesn't get a bottom pane that squeezes the top row to its minimums.
    local h = math.max(3, math.min(vim.o.lines - 6, s.bottom_h or s.bottom_height))
    pcall(vim.api.nvim_win_set_height, s.bottom, h)
    -- Pin the height so automatic reflows leave this pane alone: without this,
    -- Neovim's proportional reflow scales it during an OS-window drag (and
    -- portrait's enforce_column can steal rows from it), and the snap back to
    -- bottom_height afterwards reads as the pane jerking. Explicit sets (this
    -- one, or a user border drag) still work on a winfixheight window.
    vim.wo[s.bottom].winfixheight = true
  end
  -- Applying is not a user drag: record the dims it happened at and hold the
  -- WinResized watcher off the cascade it fires, so the (possibly clamped)
  -- applied sizes never overwrite the drag snapshot.
  s.snap_cols, s.snap_lines = vim.o.columns, vim.o.lines
  suppress_until = vim.uv.now() + 400
end

-- The bottom terminal window that shows the fastfetch splash, so baseline.splash_images
-- can anchor kitty images over it. Read-only handle; nil until the layout is built.
function M.splash_win()
  return layout_state and layout_state.bottom
end

-- Restore the panes to their startup sizes (tree width, Claude width, bottom
-- terminal height), dropping any manual-drag snapshot so the STARTUP values
-- come back. Exposed as the :LayoutReset user command; drags after this
-- re-snapshot as usual.
function M.reset()
  if not layout_state then
    vim.notify('LayoutReset: no startup layout to restore', vim.log.levels.WARN)
    return
  end
  layout_state.claude_frac = nil
  layout_state.tree_w = nil
  layout_state.bottom_h = nil
  apply_sizes()
end

-- The startup milestones the splash bar tracks, in the order they're shown.
-- Order MUST match the order build() calls splash.complete() in, so the status
-- label always names the step actually in flight: plugins, then the Claude
-- terminal, then the window juggling, then the async portrait + fastfetch tail.
local SPLASH_STEPS = {
  { key = 'plugins', label = 'loading plugins' },
  { key = 'claude', label = 'starting claude' },
  { key = 'layout', label = 'building layout' },
  { key = 'portrait', label = 'loading portrait sprite sheet' },
  { key = 'fastfetch', label = 'rendering splash' },
}

-- Open an interactive terminal in the current window and, if given, "type" a
-- command into it. We send keystrokes to the shell's channel (rather than
-- `:terminal {cmd}`, which uses a non-interactive `shell -c` that skips your rc)
-- so aliases/functions resolve and the shell stays alive after the command.
local IS_WIN = vim.fn.has('win32') == 1

-- What "pressing Enter" is when typing into a terminal job. PowerShell's line
-- editor takes a typed LF as "insert a newline" and only submits on CR, so a
-- '\n'-terminated command just sits at the prompt there.
local ENTER = IS_WIN and '\r' or '\n'

local function open_terminal(cmd)
  vim.cmd('terminal')
  if cmd then
    local job = vim.b.terminal_job_id
    -- Defer briefly so the shell has initialised and is reading input.
    vim.defer_fn(function()
      pcall(vim.api.nvim_chan_send, job, cmd .. ENTER)
    end, 200)
  end
end

local FLOWERFETCH = vim.fn.expand('$HOME/.config/fastfetch/flowerfetch.sh')

-- How the splash is measured off-screen, and what is typed into the bottom
-- terminal to render it / to just clear to the resting prompt. Windows has no
-- bash to run flowerfetch with (the `bash` on PATH is the WSL launcher, which
-- without a distro prints an error instead) and its terminal is PowerShell or
-- cmd, where `command clear` is an error -- so there we measure the native
-- fastfetch (exactly what the terminal renders) and clear with `cls`, which
-- both of those shells understand.
local SPLASH_MEASURE = IS_WIN and { 'fastfetch' } or { 'bash', FLOWERFETCH }
local SPLASH_RENDER = IS_WIN and { 'cls', 'fastfetch' } or { 'command clear; fastfetch' }
local SPLASH_CLEAR = IS_WIN and { 'cls' } or { 'command clear' }

-- Bottom terminal rows (before the prompt line) when the splash couldn't be
-- measured, so there is no natural height to fit.
local DEFAULT_BOTTOM_ROWS = 10

-- Auto-size the code column to the MINIMUM width that fits the fastfetch splash
-- without wrapping (the bottom terminal sits under the code view, so that's the
-- width it renders at), then shrink the pane to the splash height + the resting
-- prompt line. We render flowerfetch once off-screen (COLUMNS huge, so it can't
-- self-wrap) to learn its natural width (widest line) and line count; set the
-- left area to that width plus the tree column (Claude absorbs the rest); and
-- only THEN send the splash to the bottom terminal, so it renders at the final
-- width and never wraps. Deterministic and async, so startup isn't blocked while
-- fastfetch renders.
--
-- A splash that can't be measured (renderer missing, or it failed) must not
-- take the layout down with it: everything below still runs with maxw/count
-- at 0 -- the panes are sized, layout_state is recorded (the bottom collapse
-- handle, :LayoutReset and the OS-resize restore all hang off it) and the
-- splash step completes -- there is just no splash to fit or render.
local function fit_layout_to_fastfetch(claude, bottom, bottom_job, treecol)
  local function fit(res)
    local maxw, count = 0, 0
    -- A failed run's output is an error message, not a splash: don't measure it.
    local out = res.code == 0 and res.stdout or ''
    for _, line in ipairs(vim.split(out, '\n', { trimempty = false })) do
      -- Strip SGR colour codes, then measure display columns (handles the wide
      -- braille/box-drawing glyphs in the logo).
      local clean = line:gsub('\27%[[0-9;]*m', '')
      if clean ~= '' then
        count = count + 1
        maxw = math.max(maxw, vim.fn.strdisplaywidth(clean))
      end
    end
    local measured = count > 0

    -- Width: Claude holds its fixed reading width (M.CLAUDE_WIDTH); the left
    -- area -- tree column + code column -- absorbs everything else (-1 for the
    -- column divider, minus the banner frame's own edge columns). baseline.banners'
    -- edge frame consumes columns of its own (the heart columns + their blank gap
    -- columns), so subtract its overhead too.
    local edge = require('baseline.banners').edge_overhead()
    local claude_w = math.min(vim.o.columns - 20, M.CLAUDE_WIDTH)
    local left_w = math.max(20, vim.o.columns - claude_w - 1 - edge)
    local tree_w = (treecol and vim.api.nvim_win_is_valid(treecol))
        and vim.api.nvim_win_get_width(treecol)
      or M.TREE_WIDTH

    -- Panels that start COLLAPSED (their handles expand them on demand):
    --  * tree column: when granting its fixed width would squish the code
    --    column below MIN_CODE_WIDTH -- the code view takes the full left area
    --    rather than being squeezed.
    --  * bottom terminal: by default (START_BOTTOM_COLLAPSED), and regardless
    --    when the code column comes out narrower than the splash's natural
    --    width, so fastfetch would wrap.
    local collapse_tree = (left_w - tree_w - 1) < M.MIN_CODE_WIDTH
    local term_w = math.max(1, collapse_tree and left_w or (left_w - tree_w - 1))
    local splash_fits = measured and term_w >= maxw
    local collapse_bottom = M.START_BOTTOM_COLLAPSED or term_w < maxw

    -- Height of the bottom terminal: the splash's natural line count plus the
    -- resting prompt line. No wrap accounting: when the code column is too
    -- narrow for the splash it isn't rendered at all (below), and the natural
    -- height beats a near-full-screen pane sized to the wrapped line count.
    local bottom_height = math.max(3, math.min(vim.o.lines - 6, (measured and count or DEFAULT_BOTTOM_ROWS) + 2))

    -- The bottom terminal's buffer, while its window is certainly still open
    -- (the pane may be collapsed -- closed -- a few lines down).
    local bottom_buf = vim.api.nvim_win_is_valid(bottom) and vim.api.nvim_win_get_buf(bottom) or nil

    -- Remember the startup sizes + windows so :LayoutReset can restore them, then
    -- apply them.
    layout_state = {
      claude = claude,
      bottom = bottom,
      treecol = treecol,
      bottom_height = bottom_height,
    }
    apply_sizes()

    -- Start the panels that didn't fit collapsed. Done AFTER apply_sizes so the
    -- code view absorbs their space at the final pane sizes, and with explicit
    -- saved sizes so expanding from the handle restores the startup defaults.
    local sidebar = require('baseline.sidebar')
    if collapse_tree then
      sidebar.collapse('tree', tree_w)
    end
    if collapse_bottom then
      sidebar.collapse('bottom', bottom_height)
    end

    -- Render the splash into the bottom terminal (no wrap as long as the code
    -- column's width >= maxw). When the code column is narrower than the
    -- splash's natural width fastfetch could only ever render wrapped
    -- (expanding the handle restores the pane's HEIGHT, never that width); skip
    -- it and just clear to the resting prompt. Same when there was nothing to
    -- measure.
    --
    -- A pane that starts collapsed is only cleared now, and gets its splash
    -- when it is first OPENED (M.bottom_opened): the handle eases the pane up
    -- from zero rows, and a terminal squeezed that small scrolls its screen
    -- away -- through Windows' ConPTY it never comes back -- so a splash
    -- rendered now would be gone by the time there was a pane to see it in.
    -- Typing in that shell first (it is a tab in the Claude pane too) forfeits
    -- the splash rather than have it clear your session later.
    if bottom_job then
      local function type_in(cmds)
        pcall(vim.api.nvim_chan_send, bottom_job, table.concat(cmds, ENTER) .. ENTER)
      end
      if not collapse_bottom then
        type_in(splash_fits and SPLASH_RENDER or SPLASH_CLEAR)
      else
        type_in(SPLASH_CLEAR)
        if splash_fits and bottom_buf then
          pending_splash = function()
            type_in(SPLASH_RENDER)
          end
          vim.api.nvim_create_autocmd('TermEnter', {
            group = vim.api.nvim_create_augroup('StartupSplashPending', { clear = true }),
            buffer = bottom_buf,
            once = true,
            callback = function()
              pending_splash = nil
            end,
          })
        end
      end
    end

    -- Splash rendered: the last startup milestone is done.
    splash.complete('fastfetch')
  end

  -- vim.system throws when the renderer isn't installed at all; that must not
  -- abort build() halfway through, so fit without a measurement instead.
  local opts = { env = { COLUMNS = '1000' }, text = true }
  if not pcall(vim.system, SPLASH_MEASURE, opts, vim.schedule_wrap(fit)) then
    vim.schedule(function()
      fit({ code = -1 })
    end)
  end
end

-- Look for a `notes.md` at the base of the repo (git top-level, falling back to
-- the cwd). Returns its absolute path if it exists, otherwise nil. Used so the
-- code view opens on your notes instead of a blank buffer when one is present.
local function repo_notes_path()
  local root = vim.loop.cwd()
  local out = vim.fn.systemlist({ 'git', '-C', root, 'rev-parse', '--show-toplevel' })
  if vim.v.shell_error == 0 and out[1] and out[1] ~= '' then
    root = out[1]
  end
  local path = root .. '/notes.md'
  if vim.loop.fs_stat(path) then
    return path
  end
  return nil
end

local function build()
  -- Predictable split directions: new splits go right / below.
  vim.o.splitright = true
  vim.o.splitbelow = true
  -- Manual pane sizes must stick. With equalalways (the default) Neovim re-equalises
  -- every split/close, which fights deliberate resizes; we size the panes ourselves.
  vim.o.equalalways = false

  -- Plugins finished loading before VimEnter fired; mark it as the first tick.
  splash.complete('plugins')

  local code = vim.api.nvim_get_current_win()
  -- Top-left pane keeps the bare-`nvim` empty [No Name] buffer (a blank file) so
  -- the code view opens ready to type in, not on the README. Every pane lists its
  -- buffers as tabs automatically (baseline.panetabs derives the role from the
  -- buffer), so no pane needs tagging here.

  -- Right column: a full-height terminal running Claude. It shares the terminal
  -- tabs with the bottom terminal (every terminal pane lists all terminals).
  vim.cmd('vsplit')
  local claude = vim.api.nvim_get_current_win()
  -- Tagged (not inferred from the buffer name): open_terminal spawns a plain
  -- shell and TYPES the claude command into it afterwards, so the terminal
  -- buffer's name is permanently "...:/bin/zsh" (or whatever $SHELL is), never
  -- "claude" -- baseline.scrollguard needs a reliable way to find this window.
  vim.api.nvim_win_set_var(claude, 'is_claude_pane', true)
  open_terminal('claude --dangerously-skip-permissions')
  splash.complete('claude')

  -- Tree column | code view split FIRST, so the tree column owns the full height
  -- of the left area (the terminal splits off the code view afterwards and sits
  -- under the code only). vsplit (splitright) opens the new window to the right
  -- and focuses it; that new window becomes the code view, and the original
  -- window becomes the tree column.
  vim.api.nvim_set_current_win(code)
  vim.cmd('vsplit')
  local newcode = vim.api.nvim_get_current_win()
  local treecol = code -- original (left) window -> tree column
  require('baseline.portrait').setup_center(treecol)
  code = newcode -- the right window is now the code view (follow + focus track it)

  -- Code column, bottom: a terminal showing just the fastfetch splash, then the
  -- resting prompt. Split off the code view AFTER the tree|code split so it sits
  -- under the code only and the tree column keeps its full height. We open it
  -- WITHOUT a command and let fit_layout_to_fastfetch render the splash later —
  -- only after the code column has been sized to fastfetch's natural width, so it
  -- renders without wrapping. (The `command clear` it sends wipes the auto
  -- splash+ls the interactive shell prints on startup; `fastfetch` reprints only
  -- the splash.)
  vim.api.nvim_set_current_win(code)
  vim.cmd('split')
  local bottom = vim.api.nvim_get_current_win()
  open_terminal()
  local bottom_job = vim.b.terminal_job_id

  -- If the repo has a notes.md at its base, open it in the code view in place of
  -- the bare [No Name] buffer, so you land on your notes ready to edit.
  local notes = repo_notes_path()
  if notes then
    vim.api.nvim_win_call(code, function()
      vim.cmd('edit ' .. vim.fn.fnameescape(notes))
    end)
  end

  -- Equalise so the three columns start evenly; fit_layout_to_fastfetch then sets
  -- the final widths (left area = fastfetch's natural width, Claude the rest) once
  -- it has measured the splash.
  vim.api.nvim_set_current_win(code)
  vim.cmd('wincmd =')
  -- wincmd = just equalised the tree column away from its fixed width; pin it back
  -- immediately rather than waiting on fit_layout_to_fastfetch's async measurement
  -- (which can be slow, or never land if the fastfetch script fails), so the tree
  -- is never left sitting at the equalised width.
  apply_tree_width(treecol)
  splash.complete('layout')

  -- Size the left area to fit the fastfetch splash without wrapping, render it into
  -- the bottom terminal, shrink that pane to the splash height + prompt line, and
  -- give the code view the larger share of the left area (tree column the smaller).
  fit_layout_to_fastfetch(claude, bottom, bottom_job, treecol)

  -- Keep the code view following whatever file gets edited (e.g. by Claude in
  -- the right terminal) without stealing focus from the terminal.
  require('baseline.follow').start(code)

  -- Land in the Claude pane in terminal mode, ready to type at Claude.
  vim.api.nvim_set_current_win(claude)
  vim.cmd('startinsert')
end

function M.setup()
  -- Inject the callbacks baseline.sidebar reports panel state through
  -- (collapsed flags, replacement window handles) and the splash_win getter it
  -- finds the bottom pane with. sidebar must not require layout back -- layout
  -- sits above it and requires it for the startup collapse -- so every
  -- coupling point lives here, on layout's side.
  require('baseline.sidebar').wire({
    splash_win = M.splash_win,
    set_tree_collapsed = M.set_tree_collapsed,
    set_bottom_collapsed = M.set_bottom_collapsed,
    bottom_opened = M.bottom_opened,
    set_code_collapsed = M.set_code_collapsed,
    set_treecol = M.set_treecol,
    set_bottom = M.set_bottom,
  })

  -- Restore the startup pane proportions (tree width, Claude width, bottom
  -- terminal height) after any manual resizing.
  vim.api.nvim_create_user_command('LayoutReset', M.reset, {
    desc = 'Reset pane sizes to the startup layout defaults',
  })

  local group = vim.api.nvim_create_augroup('StartupLayout', { clear = true })

  -- Terminal window resized: re-apply the remembered proportions -- your latest
  -- manual sizing if you've dragged a border since startup, the startup defaults
  -- otherwise. Guarded directly on layout_state (not M.reset) so a plain
  -- `nvim <file>` session with no startup layout doesn't warn on every resize.
  --
  -- Debounced to the END of the resize: an OS window drag fires VimResized once
  -- per tick, and re-fitting the panes on every tick fires a WinResized cascade
  -- through every UI module each time -- the main source of resize jerk.
  -- Neovim's own proportional reflow keeps the layout usable while the drag is
  -- in flight (the bottom pane sits it out entirely via winfixheight); we snap
  -- back to the startup proportions once it settles. 100ms deliberately beats
  -- portrait's 150ms enforce_column settle, so the columns are back at their
  -- final widths before the squares are re-derived from them.
  local resize_timer = vim.uv.new_timer()
  vim.api.nvim_create_autocmd('VimResized', {
    group = group,
    callback = function()
      if layout_state then
        resize_timer:stop()
        resize_timer:start(100, 0, vim.schedule_wrap(apply_sizes))
      end
    end,
  })

  -- A border drag is the user re-proportioning the layout: once it settles,
  -- snapshot the new sizes so the next OS-window resize restores THESE
  -- proportions instead of the startup defaults (:LayoutReset stays the hard
  -- reset). Two guards separate a drag from everything else that fires
  -- WinResized: the screen dims must be unchanged since the last apply/snapshot
  -- (an OS resize reflow changes them before apply_sizes runs), and apply_sizes'
  -- own resize cascade lands inside its suppress_until window.
  local snapshot_timer = vim.uv.new_timer()
  vim.api.nvim_create_autocmd('WinResized', {
    group = group,
    callback = function()
      if not layout_state then return end
      snapshot_timer:stop()
      snapshot_timer:start(200, 0, vim.schedule_wrap(function()
        local s = layout_state
        if s and vim.uv.now() >= suppress_until
          and vim.o.columns == s.snap_cols and vim.o.lines == s.snap_lines then
          snapshot_sizes()
        end
      end))
    end,
  })

  vim.api.nvim_create_autocmd('VimEnter', {
    group = group,
    callback = function()
      if vim.fn.argc() > 0 then
        -- Opened with file(s): keep the plain side-panel tree, no splash.
        pcall(vim.cmd, 'NvimTreeOpen')
        return
      end
      -- Hold the portrait heads back before the splash even goes up: kitty images
      -- are composited by the terminal, not Neovim, so they'd otherwise bleed
      -- through the splash's blank (transparent) cells while it's still covering
      -- the window juggling. Reopened by portrait.lua's own 'SplashClosed' listener.
      require('baseline.portrait').hold_reveal()
      -- Paint the splash synchronously (before the deferred build) so it covers
      -- the window juggling, and advance its bar when the portrait sheet lands.
      splash.show(SPLASH_STEPS)
      vim.api.nvim_create_autocmd('User', {
        pattern = 'PortraitReady',
        once = true,
        callback = function()
          splash.complete('portrait')
        end,
      })
      -- Defer so the rest of startup settles before we reshape the windows.
      vim.schedule(build)
    end,
  })
end

return M
