-- Collapse/expand handles for the left-area panels.
--
--   * TREE handle -- on the separator to the LEFT of the file tree. Eases the
--     whole tree column's WIDTH (portrait pane + file tree share that column) down
--     to 0 and then CLOSES the portrait + tree windows. Closing (rather than just
--     resting at 0) is what merges the two separators into one: a 0-width window
--     still reserves its own separator column next to the frame's, so the code view
--     would show two lines side by side; with the windows gone the code sits
--     directly against the frame -- a single separator. Expanding re-splits the
--     column off the code view (portrait.rebuild_column) and eases it back open.
--   * BOTTOM handle -- at the bottom-middle of the code column's terminal pane
--     (the terminal sits under the code view; the tree column runs full height
--     beside it). Eases that pane's HEIGHT down to 0 and then CLOSES the window
--     (the terminal BUFFER + job stay alive); the code view absorbs the freed
--     rows. Expanding re-splits it below the code view and eases it back open.
--   * CODE handle -- on the heart line at the LEFT of the Claude pane, and only
--     while the tree column is collapsed (the two nest: the tree folds away
--     first, then the code column). Eases the code column's WIDTH down to 0 and
--     then CLOSES every window in it -- the code view, its terminal, any split
--     of your own; buffers and jobs stay alive -- so the Claude terminal is the
--     only pane left. Expanding re-splits the code view off the Claude pane,
--     eases it back open, and brings the terminal back if it was open.
--
-- All are eased with an easeInOutCubic size sweep on a ~60fps uv timer, so
-- open/close reads as one fluid slide. As the tree column narrows, baseline.portrait's
-- own WinResized handler re-crops the head into the shrinking box for free; the head
-- is dropped (portrait.set_hidden) just before its window closes.
--
-- Clicks are NOT wired as their own <LeftMouse> map -- baseline.panetabs owns the
-- one global left-button router; setup() registers M.click (screen-coordinate hit
-- test against each handle's rect) as a click region there. The layout
-- orchestrator is told when a panel collapses (so its OS-resize size restore
-- doesn't fight the sliver) through callbacks it injects via M.wire -- sidebar
-- itself never requires baseline.layout, which sits above it and requires it back.

local api = vim.api
local frameclock = require('baseline.frameclock')
local theme = require('baseline.theme')
local panes = require('baseline.panes')
local M = {}

-- Callbacks into the layout orchestrator, injected by baseline.layout at setup
-- (M.wire). No-op defaults so the handles still work standalone -- in a session
-- where the custom startup layout was never built, splash_win() returning nil
-- just means there is no bottom pane to hang a handle on.
local layout_hooks = {
  splash_win = function() return nil end, -- the bottom terminal window, or nil
  set_tree_collapsed = function(_) end,
  set_bottom_collapsed = function(_) end,
  bottom_opened = function() end, -- the bottom terminal finished easing open
  set_code_collapsed = function(_) end,
  set_treecol = function(_) end, -- new tree-column window after a rebuild
  set_bottom = function(_) end, -- new bottom terminal window after a re-split
}

function M.wire(hooks)
  for k, v in pairs(hooks) do
    layout_hooks[k] = v
  end
end

-- Arrow glyphs come from theme.glyphs (tree_close/tree_open, bottom_close/
-- bottom_open, code_close/code_open); the arrow colour is theme.palette.gold
-- (panetabs' grab gold).
M.config = {
  collapsed_size = 0, -- fully gone: only the separator + handle remain
  duration = 220, -- ms for the open/close sweep
}

-- Per-panel state ------------------------------------------------------------

-- Each panel tracks whether it is collapsed, the size to restore on expand, and
-- its own animation timer. `rect` is the handle's current screen-anchored
-- rectangle (0-based editor cells) for the click router, or nil when the panel
-- has no window to attach to.
local panels = {
  tree = { collapsed = false, saved = nil, anim = { timer = nil, active = false }, rect = nil },
  bottom = { collapsed = false, saved = nil, anim = { timer = nil, active = false }, rect = nil },
  -- `saved` here is the CLAUDE pane's width to give back on expand (the code
  -- column absorbs the rest, like at startup), not the column's own width.
  code = { collapsed = false, saved = nil, anim = { timer = nil, active = false }, rect = nil },
}

-- Zero-collapse plumbing -----------------------------------------------------
--
-- A window can only shrink to 0 cells while winminwidth/winminheight are 0 AND it
-- is not the current window (both are Neovim rules). We relax the minimums only
-- while a panel is collapsed or animating, and restore the captured defaults once
-- every panel is fully open again, so the rest of the session keeps normal
-- minimum window sizes.
local saved_winmin = { w = 1, h = 1 }

local function relax_winmin()
  vim.o.winminwidth = 0
  vim.o.winminheight = 0
end

local function sync_winmin()
  for _, p in pairs(panels) do
    if p.collapsed or p.anim.active then
      relax_winmin()
      return
    end
  end
  vim.o.winminwidth = saved_winmin.w
  vim.o.winminheight = saved_winmin.h
end

-- Move focus off `wins` (the pane about to collapse) to a normal content window
-- -- the code view by preference -- so the pane can reach 0 cells. No-op when
-- focus is already elsewhere.
local function focus_away(wins)
  local cur = api.nvim_get_current_win()
  local excluded = {}
  for _, w in ipairs(wins) do
    excluded[w] = true
  end
  if not excluded[cur] then
    return
  end
  local fallback
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if not excluded[w] and api.nvim_win_is_valid(w) and panes.is_content(w) then
      fallback = fallback or w
      if vim.bo[api.nvim_win_get_buf(w)].buftype == '' then
        api.nvim_set_current_win(w) -- a real file pane (the code view): prefer it
        return
      end
    end
  end
  if fallback then
    api.nvim_set_current_win(fallback)
  end
end

-- The code view (baseline.panes). While the tree column is fully collapsed
-- (closed) this is the window sitting where the column was, and the one we
-- re-split the column off on expand.
local code_win = panes.code_win

-- Geometry -------------------------------------------------------------------

-- The left tree column: the file-tree window plus every real window sharing its
-- left edge AND width (the portrait square above it). The bottom terminal lives
-- in the code column (different left edge), so it never matches. nil when there
-- is no portrait column (the `nvim <file>` side-panel fallback).
local function column()
  local tree = require('baseline.portrait').tree_win()
  if not (tree and api.nvim_win_is_valid(tree)) then
    return nil
  end
  local tpos = api.nvim_win_get_position(tree)
  local left, width = tpos[2], api.nvim_win_get_width(tree)
  local top = tpos[1]
  local bottom = tpos[1] + api.nvim_win_get_height(tree)
  local wins = { tree }
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if w ~= tree and api.nvim_win_is_valid(w) and api.nvim_win_get_config(w).relative == '' then
      local p = api.nvim_win_get_position(w)
      if p[2] == left and api.nvim_win_get_width(w) == width then
        wins[#wins + 1] = w
        top = math.min(top, p[1])
        bottom = math.max(bottom, p[1] + api.nvim_win_get_height(w))
      end
    end
  end
  return { win = tree, wins = wins, left = left, width = width, top = top, bottom = bottom }
end

-- The bottom terminal pane (the fastfetch splash pane), or nil when the custom
-- layout was never built. Height excludes the winbar; total rows adds it back.
local function bottom_pane()
  local win = layout_hooks.splash_win()
  if not (win and api.nvim_win_is_valid(win)) then
    return nil
  end
  local pos = api.nvim_win_get_position(win)
  local has_winbar = api.nvim_get_option_value('winbar', { win = win }) ~= ''
  local rows = api.nvim_win_get_height(win) + (has_winbar and 1 or 0)
  return {
    win = win,
    top = pos[1],
    left = pos[2],
    width = api.nvim_win_get_width(win),
    rows = rows,
  }
end

-- The Claude pane (the right-hand terminal column baseline.layout builds), or
-- nil when the custom layout was never built. Rows include the winbar.
local function claude_pane()
  local win = panes.claude_win()
  if not win then
    return nil
  end
  local pos = api.nvim_win_get_position(win)
  local has_winbar = api.nvim_get_option_value('winbar', { win = win }) ~= ''
  return {
    win = win,
    top = pos[1],
    left = pos[2],
    width = api.nvim_win_get_width(win),
    rows = api.nvim_win_get_height(win) + (has_winbar and 1 or 0),
  }
end

-- Every real window other than the Claude pane -- what has to go for Claude to
-- be the only pane. With the tree column collapsed that is the code column: the
-- code view, its terminal when open, and any split of your own.
local function beside_claude(claude)
  local wins = {}
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if w ~= claude and api.nvim_win_is_valid(w) and panes.is_content(w) then
      wins[#wins + 1] = w
    end
  end
  return wins
end

-- Handle rendering -----------------------------------------------------------

local btn_pool = require('baseline.overlay').new('sidebar')

local function close_button(which)
  btn_pool:release(which)
end

-- Position/repaint panel `which`'s handle at editor cell (row,col). Vertical
-- handles (the tree column) are a 1-col × 3-row strip: a heart above and below
-- the arrow, blending into the banner's heart separator. Horizontal handles
-- (the terminal) are a 1-row × 3-col strip. The arrow cell is highlighted
-- SidebarToggle either way. The pool signature-gates the repaint, so the
-- frameclock can call this every frame cheaply. Refreshes p.rect for the
-- click router; the floats themselves are not focusable (clicks go through
-- the panetabs router / M.click).
local function place_button(which, row, col, orient, glyph)
  local p = panels[which]
  if row < 0 or col < 0 or row >= vim.o.lines or col >= vim.o.columns then
    close_button(which)
    p.rect = nil
    return
  end
  local w = orient == 'v' and 1 or 3
  local h = orient == 'v' and 3 or 1
  local heart = theme.glyphs.heart
  p.rect = { row = row, col = col, width = w, height = h }
  local lines, marks
  if orient == 'v' then
    lines = { heart, glyph, heart }
    marks = { { 1, 0, #glyph, 'SidebarToggle' } }
  else
    lines = { heart .. glyph .. heart }
    marks = { { 0, #heart, #heart + #glyph, 'SidebarToggle' } }
  end
  btn_pool:claim(which, {
    row = row,
    col = col,
    width = w,
    height = h,
    zindex = theme.Z.handle, -- above the banner separators and tab tops
    lines = lines,
    marks = marks,
    winhl = 'Normal:BannerVSep,NormalNC:BannerVSep',
  })
end

-- Repaint every handle from the current layout. While the code column is
-- collapsed the tree and terminal handles are withheld: both panels re-split
-- off the code view, which isn't there -- the code handle brings it back first.
local function paint_buttons()
  local overhead = require('baseline.banners').left_overhead()
  local code_gone = panels.code.collapsed
  local c = column()
  if c then
    -- Vertical handle on the heart separator to the LEFT of the tree (the left
    -- edge frame's column), centred on the column. left_overhead() is the heart
    -- edge window + its blank gap, so c.left minus it lands on the heart line.
    local col = math.max(0, c.left - overhead)
    local cy = math.floor((c.top + c.bottom) / 2)
    local row = math.max(c.top, math.min(cy - 1, c.bottom - 3))
    place_button('tree', row, col, 'v', panels.tree.collapsed and theme.glyphs.tree_open or theme.glyphs.tree_close)
  elseif panels.tree.collapsed and not code_gone then
    -- Fully collapsed (windows closed): the column is gone, so anchor the handle to
    -- the single separator now left of the code view.
    local cw = code_win()
    if cw then
      local pos = api.nvim_win_get_position(cw)
      local h = api.nvim_win_get_height(cw)
      local cy = pos[1] + math.floor(h / 2)
      local col = math.max(0, pos[2] - overhead)
      local row = math.max(pos[1], math.min(cy - 1, pos[1] + h - 3))
      place_button('tree', row, col, 'v', theme.glyphs.tree_open)
    else
      close_button('tree')
      panels.tree.rect = nil
    end
  else
    close_button('tree')
    panels.tree.rect = nil
  end

  local brow = vim.o.lines - 1 -- the statusline row (the screen's very bottom)
  local b = bottom_pane()
  if b then
    -- Horizontal handle at the bottom-middle, on the statusline row -- the same
    -- row the expand handle uses once the terminal is collapsed, so toggling
    -- never moves the button.
    local col = math.max(0, b.left + math.floor(b.width / 2) - 1)
    place_button('bottom', brow, col, 'h', panels.bottom.collapsed and theme.glyphs.bottom_open or theme.glyphs.bottom_close)
  elseif panels.bottom.collapsed and not code_gone then
    -- Terminal closed: drop the expand handle onto the statusline row (the very
    -- bottom), centred on the code column (where the terminal re-splits), so it
    -- sits where the open handle does.
    local cw = code_win()
    if cw then
      local pos = api.nvim_win_get_position(cw)
      local col = math.max(0, pos[2] + math.floor(api.nvim_win_get_width(cw) / 2) - 1)
      place_button('bottom', brow, col, 'h', theme.glyphs.bottom_open)
    else
      close_button('bottom')
      panels.bottom.rect = nil
    end
  else
    close_button('bottom')
    panels.bottom.rect = nil
  end

  -- Vertical handle on the heart line at the Claude pane's LEFT, offered once
  -- the tree column is out of the way: the separator between the code column
  -- and Claude -- or, when that column is gone and Claude sits flush against
  -- the frame, the left edge's heart column, where the tree handle was.
  local cl = claude_pane()
  if
    cl
    and panels.tree.collapsed
    and not panels.tree.anim.active
    and (code_gone or #beside_claude(cl.win) > 0)
  then
    local flush = cl.left <= overhead
    local col = math.max(0, cl.left - (flush and overhead or 1))
    local cy = cl.top + math.floor(cl.rows / 2)
    local row = math.max(cl.top, math.min(cy - 1, cl.top + cl.rows - 3))
    place_button('code', row, col, 'v', code_gone and theme.glyphs.code_open or theme.glyphs.code_close)
  else
    close_button('code')
    panels.code.rect = nil
  end
end

-- Animation ------------------------------------------------------------------

local function ease(p) -- easeInOutCubic
  if p < 0.5 then
    return 4 * p * p * p
  end
  local q = -2 * p + 2
  return 1 - (q * q * q) / 2
end

-- Drive `panel.anim` from `from` to `to`, calling setter(size) each frame and
-- on_done() when it settles. Keeping equalalways off so the size change stays put.
local function animate(panel, from, to, setter, on_done)
  local a = panel.anim
  if a.timer then
    a.timer:stop()
  else
    a.timer = vim.uv.new_timer()
  end
  local start = vim.uv.now()
  a.active = true
  a.timer:start(
    0,
    16,
    vim.schedule_wrap(function()
      local t = math.min(1, (vim.uv.now() - start) / M.config.duration)
      local size = math.floor(from + (to - from) * ease(t) + 0.5)
      local ea = vim.o.equalalways
      vim.o.equalalways = false
      setter(math.max(M.config.collapsed_size, size))
      vim.o.equalalways = ea
      frameclock.request('sidebar')
      if t >= 1 then
        a.timer:stop()
        a.active = false
        if on_done then
          on_done()
        end
      end
    end)
  )
end

-- Public API -----------------------------------------------------------------

-- Toggle the tree column. Collapsing eases its WIDTH to 0 and then CLOSES the
-- portrait + tree windows, so the column stops reserving its own separator column
-- and the code view sits directly against the frame -- a single separator line,
-- not two. Expanding re-splits the column off the code view (portrait.rebuild_column)
-- and eases it back open.
local set_tree_width = function(w)
  local cc = column()
  if cc then
    pcall(api.nvim_win_set_width, cc.win, w)
  end
end

local function toggle_tree()
  local p = panels.tree
  -- Not while the code column is folding or gone: the tree re-splits off it.
  if p.anim.active or panels.code.anim.active or panels.code.collapsed then
    return
  end
  local portrait = require('baseline.portrait')
  if not p.collapsed then
    local c = column()
    if not c then
      return
    end
    p.saved = c.width
    focus_away(c.wins) -- the column can only reach 0 while it isn't current
    relax_winmin()
    animate(p, c.width, 0, set_tree_width, function()
      portrait.set_hidden(true) -- drop the head before its window goes
      local sq, tr = portrait.square_win(), portrait.tree_win()
      if sq then pcall(api.nvim_win_close, sq, true) end
      if tr then pcall(api.nvim_win_close, tr, true) end
      p.collapsed = true
      layout_hooks.set_tree_collapsed(true)
      sync_winmin()
      frameclock.request('sidebar')
    end)
  else
    local code = code_win()
    if not code then
      return
    end
    layout_hooks.set_tree_collapsed(false)
    -- Recreate the column to the LEFT of the code view, rebuild the head + tree.
    api.nvim_set_current_win(code)
    vim.cmd('leftabove vsplit')
    local container = api.nvim_get_current_win()
    -- The vsplit only divided the code view's OWN rows, so when the bottom
    -- terminal is open it still spans under both new columns. Move it back to a
    -- split directly below the code view; the container then stretches over the
    -- full height of the left area, matching the startup layout.
    local b = bottom_pane()
    if b then
      local h = api.nvim_win_get_height(b.win)
      if pcall(vim.fn.win_splitmove, b.win, code, { vertical = false, rightbelow = true }) then
        pcall(api.nvim_win_set_height, b.win, h)
      end
    end
    -- rebuild_column keeps the head HIDDEN (kitty paints hit the terminal
    -- immediately, so a paint at the container's current half-view width would
    -- flash a huge head). Squeeze the column to 0 first, THEN reveal: the head
    -- appears at the sweep's starting size and grows with it.
    portrait.rebuild_column(container)
    layout_hooks.set_treecol(portrait.tree_win())
    api.nvim_set_current_win(code)
    relax_winmin()
    pcall(api.nvim_win_set_width, portrait.tree_win() or container, 0)
    portrait.set_hidden(false)
    animate(p, 0, p.saved or 28, set_tree_width, function()
      p.collapsed = false
      sync_winmin()
      frameclock.request('sidebar')
    end)
  end
end

-- Hide/restore the terminal pane's tab row (winbar) and its tab-tops overlay, so
-- the tabs animate away with the pane. Setting winbar '' reallocates the winbar
-- row to text (the window's outer size is unchanged), so callers must re-read the
-- height afterwards. See the accounting in toggle_bottom.
local function terminal_tabs(win, hide)
  if hide then
    require('baseline.panetabs').set_role(win, false) -- drop the tab-tops overlay
    pcall(api.nvim_win_set_var, win, 'sidebar_no_winbar', true)
  else
    require('baseline.panetabs').set_role(win, nil) -- restore the auto role
    pcall(api.nvim_win_del_var, win, 'sidebar_no_winbar')
  end
  require('baseline.winbar').apply(win)
  frameclock.request('sidebar')
end

-- Toggle the bottom terminal. Like the tree, collapsing eases its HEIGHT to 0 and
-- then CLOSES the window (keeping the terminal BUFFER + job alive) so no leftover
-- row is reserved -- the code view extends clean to the bottom.
--
-- The terminal lives in the code column (under the code view only; the tree
-- column runs full height beside it), so expanding is a plain split below the
-- code window -- the tree column is never touched. The tab row (winbar) is
-- dropped on collapse and restored on expand.
local function toggle_bottom()
  local p = panels.bottom
  -- Not while the code column is folding or gone: the pane re-splits off it.
  if p.anim.active or panels.code.anim.active or panels.code.collapsed then
    return
  end
  if not p.collapsed then
    local b = bottom_pane()
    if not b then
      return
    end
    local win = b.win
    p.saved = api.nvim_win_get_height(win) -- expanded text height, winbar excluded
    p.buf = api.nvim_win_get_buf(win) -- kept alive so expand can re-show it
    focus_away({ win }) -- the pane can only reach 0 while it isn't current
    terminal_tabs(win, true) -- tabs slide away up front
    relax_winmin()
    local set = function(h)
      if api.nvim_win_is_valid(win) then
        pcall(api.nvim_win_set_height, win, h)
      end
    end
    animate(p, api.nvim_win_get_height(win), 0, set, function()
      if api.nvim_win_is_valid(win) then
        pcall(api.nvim_win_close, win, false) -- window gone; buffer/job stay
      end
      p.collapsed = true
      layout_hooks.set_bottom_collapsed(true)
      sync_winmin()
      frameclock.request('sidebar')
    end)
  else
    local code = code_win()
    if not code or not (p.buf and api.nvim_buf_is_valid(p.buf)) then
      return
    end
    layout_hooks.set_bottom_collapsed(false)
    -- Split the terminal back off below the code view, re-show the buffer.
    api.nvim_set_current_win(code)
    vim.cmd('belowright split')
    local nterm = api.nvim_get_current_win()
    pcall(api.nvim_win_set_buf, nterm, p.buf)
    pcall(api.nvim_set_option_value, 'winfixheight', true, { win = nterm })
    layout_hooks.set_bottom(nterm)
    terminal_tabs(nterm, false) -- restore tabs before the sweep
    -- Squeeze to 0 before the first redraw, then ease open.
    api.nvim_set_current_win(code)
    relax_winmin()
    pcall(api.nvim_win_set_height, nterm, 0)
    local set = function(h)
      if api.nvim_win_is_valid(nterm) then
        pcall(api.nvim_win_set_height, nterm, h)
      end
    end
    animate(p, 0, p.saved or 9, set, function()
      p.collapsed = false
      sync_winmin()
      frameclock.request('sidebar')
      layout_hooks.bottom_opened()
    end)
  end
end

-- Instant, animation-free collapse of the tree column or the bottom terminal.
-- baseline.layout calls this at startup for the terminal (it starts collapsed)
-- and for a tree column that doesn't fit the screen (it would squish the code
-- view), so the panel starts collapsed instead of squeezed. Same end
-- state as the toggles' collapse branches -- windows closed, handle showing the
-- expand arrow -- just without the eased sweep. `saved_size` seeds what expanding
-- from the handle restores (the tree width / terminal height in cells).
function M.collapse(which, saved_size)
  local p = panels[which]
  if not p or p.collapsed or p.anim.active then
    return
  end
  if which == 'tree' then
    local c = column()
    if not c then
      return
    end
    p.saved = saved_size or c.width
    focus_away(c.wins)
    local portrait = require('baseline.portrait')
    portrait.set_hidden(true) -- drop the head before its window goes
    local sq, tr = portrait.square_win(), portrait.tree_win()
    if sq then pcall(api.nvim_win_close, sq, true) end
    if tr then pcall(api.nvim_win_close, tr, true) end
    p.collapsed = true
    layout_hooks.set_tree_collapsed(true)
  elseif which == 'bottom' then
    local b = bottom_pane()
    if not b then
      return
    end
    p.saved = saved_size or api.nvim_win_get_height(b.win)
    p.buf = api.nvim_win_get_buf(b.win) -- kept alive so expand can re-show it
    focus_away({ b.win })
    terminal_tabs(b.win, true)
    pcall(api.nvim_win_close, b.win, false) -- window gone; buffer/job stay
    p.collapsed = true
    layout_hooks.set_bottom_collapsed(true)
  else
    return -- the code column only collapses from its handle (toggle_code)
  end
  sync_winmin()
  frameclock.request('sidebar')
end

-- Toggle the code column: every window beside the Claude pane. Only offered
-- once the tree column is collapsed, so this is the step from "code + Claude"
-- to "Claude alone". Collapsing eases the code view's WIDTH to 0 -- the Claude
-- pane takes the columns as they free up -- and then CLOSES every other window;
-- expanding re-splits the code view off the Claude pane, re-shows its buffer
-- where you left it, and eases it back open.
--
-- The sweep drives the CODE view's width, never the Claude pane's: with the
-- code view at 0 columns, narrowing Claude directly hands the freed columns to
-- the frame's right edge window instead of the code view.
--
-- The bottom terminal is closed up front rather than swept along: a terminal
-- squeezed through 1-column widths gets its screen rewrapped to match, and its
-- job is told about every step. It goes through M.collapse, so it is remembered
-- and eases back in once the column is open again.
local function toggle_code()
  local p = panels.code
  if p.anim.active or panels.tree.anim.active or panels.bottom.anim.active then
    return
  end
  local cl = claude_pane()
  if not cl then
    return
  end
  local claude = cl.win
  local follow = require('baseline.follow')
  if not p.collapsed then
    if not panels.tree.collapsed or #beside_claude(claude) == 0 then
      return
    end
    -- What expanding brings back: the Claude pane's width, and the code view's
    -- buffer, scroll position and role as the window Claude's edits replay in
    -- (baseline.follow). Taken before the terminal below it closes -- that
    -- grows the code view and would shift its topline.
    local code = code_win()
    if code == claude then
      code = nil
    end
    local code_w = code and api.nvim_win_get_width(code)
    p.saved = cl.width
    p.buf, p.view, p.viewer = nil, nil, false
    if code then
      p.buf = api.nvim_win_get_buf(code)
      p.view = api.nvim_win_call(code, vim.fn.winsaveview)
      p.viewer = follow.detach(code)
    end
    p.reopen_bottom = bottom_pane() ~= nil
    if p.reopen_bottom then
      M.collapse('bottom')
    end
    -- Claude is about to be the only pane: land there, ready to type. (The
    -- column can only reach 0 while none of its windows is current anyway.)
    local cur = api.nvim_get_current_win()
    if cur ~= claude and panes.is_content(cur) then
      api.nvim_set_current_win(claude)
      vim.cmd('startinsert')
    end
    layout_hooks.set_code_collapsed(true)
    relax_winmin()
    local function finish()
      for _, w in ipairs(beside_claude(claude)) do
        pcall(api.nvim_win_close, w, false) -- window gone; buffer/job stay
      end
      if code and api.nvim_win_is_valid(code) then
        -- The code view refused to close (its buffer can't be hidden): give the
        -- column its width back instead of leaving a 0-wide pane behind.
        pcall(api.nvim_win_set_width, code, code_w)
        if p.viewer then
          follow.attach(code)
        end
        layout_hooks.set_code_collapsed(false)
      else
        p.collapsed = true
      end
      sync_winmin()
      frameclock.request('sidebar')
    end
    -- Sweep the code view when it really is a column to Claude's left; any
    -- other arrangement (a split of your own above or below Claude, say) has
    -- no column to slide, so it just closes.
    local anchor = code or beside_claude(claude)[1]
    if not anchor or api.nvim_win_get_position(anchor)[2] + api.nvim_win_get_width(anchor) >= cl.left then
      finish()
      return
    end
    animate(p, api.nvim_win_get_width(anchor), 0, function(w)
      if api.nvim_win_is_valid(anchor) then
        pcall(api.nvim_win_set_width, anchor, w)
      end
    end, finish)
  else
    local buf = p.buf
    if not (buf and api.nvim_buf_is_valid(buf)) then
      buf = api.nvim_create_buf(true, false) -- wiped meanwhile: a blank file instead
    end
    relax_winmin()
    -- Split the code view back off the Claude pane's left WITHOUT entering it
    -- (you are most likely mid-sentence at Claude), 1 column wide so the Claude
    -- terminal isn't cut to half its width for a frame. Squeeze it to 0 before
    -- the first redraw, then ease open.
    local ok, code = pcall(api.nvim_open_win, buf, false, { split = 'left', win = claude, width = 1 })
    if not ok then
      sync_winmin()
      return
    end
    pcall(api.nvim_win_set_width, code, 0)
    local function restore_view()
      if p.view and api.nvim_win_is_valid(code) and api.nvim_win_get_buf(code) == p.buf then
        pcall(api.nvim_win_call, code, function()
          vim.fn.winrestview(p.view)
        end)
      end
    end
    restore_view()
    if p.viewer then
      follow.attach(code)
    end
    -- Claude goes back to the width it had and the code column absorbs the rest
    -- (the startup rule), so an OS-window resize while collapsed lands in the
    -- code view. Clamped so neither side reopens under 20 columns.
    local full = api.nvim_win_get_width(claude)
    local keep = math.min(p.saved or full, math.max(1, full - 20))
    animate(p, 0, math.max(1, full - keep), function(w)
      if api.nvim_win_is_valid(code) then
        pcall(api.nvim_win_set_width, code, w)
      end
    end, function()
      p.collapsed = false
      layout_hooks.set_code_collapsed(false)
      restore_view() -- again at full width, in case the 0-wide start shifted it
      sync_winmin()
      frameclock.request('sidebar')
      if p.reopen_bottom then
        -- toggle_bottom re-splits off the code view and leaves focus there;
        -- hand it straight back, terminal-mode included.
        local cur, term = api.nvim_get_current_win(), api.nvim_get_mode().mode == 't'
        toggle_bottom()
        if api.nvim_win_is_valid(cur) and api.nvim_get_current_win() ~= cur then
          api.nvim_set_current_win(cur)
          if term then
            vim.cmd('startinsert')
          end
        end
      end
    end)
  end
end

local toggles = { tree = toggle_tree, bottom = toggle_bottom, code = toggle_code }

-- Toggle panel `which` ('tree' | 'bottom' | 'code') with its eased sweep, as a
-- click on its handle does. A no-op when that handle isn't on offer (the code
-- column while the tree is open; the tree or terminal while the code column is
-- collapsed) or the panel is mid-sweep.
function M.toggle(which)
  local fn = toggles[which]
  if fn then
    fn()
  end
end

-- Hit test a click (getmousepos result) against the handles. On a hit, schedule
-- the matching toggle and return true so the router swallows the click.
-- Registered as a click region on baseline.panetabs' router in M.setup.
function M.click(mp)
  for key, p in pairs(panels) do
    local r = p.rect
    -- getmousepos is 1-based screen cells; rects are 0-based editor cells.
    if
      r
      and mp.screencol >= r.col + 1
      and mp.screencol <= r.col + r.width
      and mp.screenrow >= r.row + 1
      and mp.screenrow <= r.row + r.height
    then
      vim.schedule(toggles[key])
      return true
    end
  end
  return false
end

-- Setup ----------------------------------------------------------------------

local function apply_hl()
  api.nvim_set_hl(0, 'SidebarToggle', { fg = theme.palette.gold, bg = 'NONE', bold = true })
end

function M.setup()
  apply_hl()
  -- Theme swap: the handle buffers bake the heart/arrow glyphs in and their
  -- signatures wouldn't notice; close them so the next frame rebuilds.
  theme.on_change('sidebar', function()
    apply_hl()
    btn_pool:reset()
    frameclock.request('sidebar')
  end)
  -- Remember the session's window-minimums so sync_winmin can restore them once
  -- every panel is open again (we drop them to 0 only while collapsed).
  saved_winmin.w = vim.o.winminwidth
  saved_winmin.h = vim.o.winminheight
  frameclock.register('sidebar', function()
    pcall(paint_buttons)
  end)

  -- The handles hit-test by raw screen coordinate (they sit on separator
  -- columns, not inside a window), so they go first on the click router.
  require('baseline.panetabs').register_click_region('sidebar', 10, M.click)

  local group = api.nvim_create_augroup('SidebarToggle', { clear = true })
  api.nvim_create_autocmd('ColorScheme', {
    group = group,
    callback = function()
      apply_hl()
      frameclock.request('sidebar')
    end,
  })
  api.nvim_create_autocmd(
    { 'WinResized', 'VimResized', 'WinNew', 'WinClosed', 'TabEnter', 'BufWinEnter' },
    { group = group, callback = function() frameclock.request('sidebar') end }
  )
  -- The layout is built later (on VimEnter); the events above fire through
  -- build() and put the handles up once the panels exist. One deferred request
  -- covers a re-source in an already-built session.
  vim.schedule(function() frameclock.request('sidebar') end)
end

return M
