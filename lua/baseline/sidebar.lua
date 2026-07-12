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
--
-- Both are eased with an easeInOutCubic size sweep on a ~60fps uv timer, so
-- open/close reads as one fluid slide. As the tree column narrows, baseline.portrait's
-- own WinResized handler re-crops the head into the shrinking box for free; the head
-- is dropped (portrait.set_hidden) just before its window closes.
--
-- Clicks are NOT wired as their own <LeftMouse> map -- baseline.panetabs owns the
-- one global left-button router, and it calls M.click() (screen-coordinate hit
-- test against each handle's rect) before its own regions. baseline.layout is told
-- when a panel collapses (set_tree_collapsed / set_bottom_collapsed there) so its
-- OS-resize size restore doesn't fight the sliver.

local api = vim.api
local frameclock = require('baseline.frameclock')
local M = {}

M.config = {
  tree_close = '◂', -- tree open: click to collapse (column slides left)
  tree_open = '▸', -- tree collapsed: click to expand
  bottom_close = '▾', -- terminal open: click to collapse (pane slides down)
  bottom_open = '▴', -- terminal collapsed: click to expand
  icon_fg = '#ffd24a', -- the arrow's colour (matches panetabs' grab gold)
  collapsed_size = 0, -- fully gone: only the separator + handle remain
  duration = 220, -- ms for the open/close sweep
}

-- Per-panel state ------------------------------------------------------------

-- Each panel tracks whether it is collapsed, the size to restore on expand, and
-- its own animation timer. `rect` is the handle's current screen-anchored
-- rectangle (0-based editor cells) for the click router, or nil when the panel
-- has no window to attach to.
local panels = {
  tree = { collapsed = false, saved = nil, anim = { timer = nil, active = false }, rect = nil, btn = { win = nil, buf = nil, sig = nil } },
  bottom = { collapsed = false, saved = nil, anim = { timer = nil, active = false }, rect = nil, btn = { win = nil, buf = nil, sig = nil } },
}

local ns = api.nvim_create_namespace('sidebar_toggle')

-- Zero-collapse plumbing -----------------------------------------------------
--
-- A window can only shrink to 0 cells while winminwidth/winminheight are 0 AND it
-- is not the current window (both are Neovim rules). We relax the minimums only
-- while a panel is collapsed or animating, and restore the captured defaults once
-- both panels are fully open again, so the rest of the session keeps normal
-- minimum window sizes.
local saved_winmin = { w = 1, h = 1 }

local function relax_winmin()
  vim.o.winminwidth = 0
  vim.o.winminheight = 0
end

local function sync_winmin()
  if panels.tree.collapsed or panels.bottom.collapsed or panels.tree.anim.active or panels.bottom.anim.active then
    relax_winmin()
  else
    vim.o.winminwidth = saved_winmin.w
    vim.o.winminheight = saved_winmin.h
  end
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
    if not excluded[w] and api.nvim_win_is_valid(w) and api.nvim_win_get_config(w).relative == '' then
      local oke, e = pcall(api.nvim_win_get_var, w, 'banner_edge')
      if not (oke and e) then
        fallback = fallback or w
        if vim.bo[api.nvim_win_get_buf(w)].buftype == '' then
          api.nvim_set_current_win(w) -- a real file pane (the code view): prefer it
          return
        end
      end
    end
  end
  if fallback then
    api.nvim_set_current_win(fallback)
  end
end

-- The code view: the leftmost normal (buftype '') content window. While the tree
-- column is fully collapsed (closed) this is the window sitting where the column
-- was, and the one we re-split the column off on expand.
local function code_win()
  local best
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if api.nvim_win_is_valid(w) and api.nvim_win_get_config(w).relative == '' then
      if vim.bo[api.nvim_win_get_buf(w)].buftype == '' then
        local oke, e = pcall(api.nvim_win_get_var, w, 'banner_edge')
        if not (oke and e) and (not best or api.nvim_win_get_position(w)[2] < api.nvim_win_get_position(best)[2]) then
          best = w
        end
      end
    end
  end
  return best
end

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
  local win = require('baseline.layout').splash_win()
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

-- Handle rendering -----------------------------------------------------------

local function close_button(p)
  if p.btn.win and api.nvim_win_is_valid(p.btn.win) then
    pcall(api.nvim_win_close, p.btn.win, true)
  end
  p.btn.win, p.btn.buf, p.btn.sig = nil, nil, nil
end

-- Fill `buf` with the handle glyphs. Vertical handles (the tree column) are a
-- 1-col × 3-row strip: a heart above and below the arrow, blending into the
-- banner's heart separator. Horizontal handles (the terminal) are a 1-row × 3-col
-- strip. The arrow cell is highlighted SidebarToggle either way.
local function set_lines(buf, orient, heart, glyph)
  if orient == 'v' then
    api.nvim_buf_set_lines(buf, 0, -1, false, { heart, glyph, heart })
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    pcall(api.nvim_buf_set_extmark, buf, ns, 1, 0, { end_col = #glyph, hl_group = 'SidebarToggle' })
  else
    api.nvim_buf_set_lines(buf, 0, -1, false, { heart .. glyph .. heart })
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    pcall(api.nvim_buf_set_extmark, buf, ns, 0, #heart, { end_col = #heart + #glyph, hl_group = 'SidebarToggle' })
  end
end

-- Position/repaint panel `p`'s handle at editor cell (row,col) with the given
-- orientation and arrow. A no-op when its signature is unchanged, so the
-- frameclock can call it every frame cheaply. Refreshes p.rect for the router.
local function place_button(p, row, col, orient, glyph)
  if row < 0 or col < 0 or row >= vim.o.lines or col >= vim.o.columns then
    close_button(p)
    p.rect = nil
    return
  end
  local w = orient == 'v' and 1 or 3
  local h = orient == 'v' and 3 or 1
  local heart = require('baseline.banners').config.heart
  local sig = table.concat({ row, col, orient, glyph }, ':')
  p.rect = { row = row, col = col, width = w, height = h }

  if p.btn.win and api.nvim_win_is_valid(p.btn.win) then
    if p.btn.sig == sig then
      return
    end
    pcall(api.nvim_win_set_config, p.btn.win, { relative = 'editor', row = row, col = col, width = w, height = h })
    set_lines(p.btn.buf, orient, heart, glyph)
    p.btn.sig = sig
    return
  end

  close_button(p)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  set_lines(buf, orient, heart, glyph)
  local ok, win = pcall(api.nvim_open_win, buf, false, {
    relative = 'editor',
    row = row,
    col = col,
    width = w,
    height = h,
    focusable = false, -- clicks go through the panetabs router (M.click), not here
    zindex = 60, -- above the banner separators (36) and tab tops (35)
    style = 'minimal',
    noautocmd = true, -- creating the float must not retrigger layout redraws
  })
  if ok then
    vim.wo[win].winhighlight = 'Normal:BannerVSep,NormalNC:BannerVSep'
    p.btn = { win = win, buf = buf, sig = sig }
  end
end

-- Repaint both handles from the current layout.
local function paint_buttons()
  local overhead = require('baseline.banners').left_overhead()
  local c = column()
  if c then
    -- Vertical handle on the heart separator to the LEFT of the tree (the left
    -- edge frame's column), centred on the column. left_overhead() is the heart
    -- edge window + its blank gap, so c.left minus it lands on the heart line.
    local col = math.max(0, c.left - overhead)
    local cy = math.floor((c.top + c.bottom) / 2)
    local row = math.max(c.top, math.min(cy - 1, c.bottom - 3))
    place_button(panels.tree, row, col, 'v', panels.tree.collapsed and M.config.tree_open or M.config.tree_close)
  elseif panels.tree.collapsed then
    -- Fully collapsed (windows closed): the column is gone, so anchor the handle to
    -- the single separator now left of the code view.
    local cw = code_win()
    if cw then
      local pos = api.nvim_win_get_position(cw)
      local h = api.nvim_win_get_height(cw)
      local cy = pos[1] + math.floor(h / 2)
      local col = math.max(0, pos[2] - overhead)
      local row = math.max(pos[1], math.min(cy - 1, pos[1] + h - 3))
      place_button(panels.tree, row, col, 'v', M.config.tree_open)
    else
      close_button(panels.tree)
      panels.tree.rect = nil
    end
  else
    close_button(panels.tree)
    panels.tree.rect = nil
  end

  local brow = vim.o.lines - 1 -- the statusline row (the screen's very bottom)
  local b = bottom_pane()
  if b then
    -- Horizontal handle at the bottom-middle, on the statusline row -- the same
    -- row the expand handle uses once the terminal is collapsed, so toggling
    -- never moves the button.
    local col = math.max(0, b.left + math.floor(b.width / 2) - 1)
    place_button(panels.bottom, brow, col, 'h', panels.bottom.collapsed and M.config.bottom_open or M.config.bottom_close)
  elseif panels.bottom.collapsed then
    -- Terminal closed: drop the expand handle onto the statusline row (the very
    -- bottom), centred on the code column (where the terminal re-splits), so it
    -- sits where the open handle does.
    local cw = code_win()
    if cw then
      local pos = api.nvim_win_get_position(cw)
      local col = math.max(0, pos[2] + math.floor(api.nvim_win_get_width(cw) / 2) - 1)
      place_button(panels.bottom, brow, col, 'h', M.config.bottom_open)
    else
      close_button(panels.bottom)
      panels.bottom.rect = nil
    end
  else
    close_button(panels.bottom)
    panels.bottom.rect = nil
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
  if p.anim.active then
    return
  end
  local portrait = require('baseline.portrait')
  local layout = require('baseline.layout')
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
      layout.set_tree_collapsed(true)
      sync_winmin()
      frameclock.request('sidebar')
    end)
  else
    local code = code_win()
    if not code then
      return
    end
    layout.set_tree_collapsed(false)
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
    layout.set_treecol(portrait.tree_win())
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
  if p.anim.active then
    return
  end
  local layout = require('baseline.layout')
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
      layout.set_bottom_collapsed(true)
      sync_winmin()
      frameclock.request('sidebar')
    end)
  else
    local code = code_win()
    if not code or not (p.buf and api.nvim_buf_is_valid(p.buf)) then
      return
    end
    layout.set_bottom_collapsed(false)
    -- Split the terminal back off below the code view, re-show the buffer.
    api.nvim_set_current_win(code)
    vim.cmd('belowright split')
    local nterm = api.nvim_get_current_win()
    pcall(api.nvim_win_set_buf, nterm, p.buf)
    pcall(api.nvim_set_option_value, 'winfixheight', true, { win = nterm })
    layout.set_bottom(nterm)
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
    end)
  end
end

-- Instant, animation-free collapse. baseline.layout calls this at startup when a
-- panel doesn't fit the screen (the splash would wrap, or the tree would squish
-- the code view), so the panel starts collapsed instead of squeezed. Same end
-- state as the toggles' collapse branches -- windows closed, handle showing the
-- expand arrow -- just without the eased sweep. `saved_size` seeds what expanding
-- from the handle restores (the tree width / terminal height in cells).
function M.collapse(which, saved_size)
  local p = panels[which]
  if not p or p.collapsed or p.anim.active then
    return
  end
  local layout = require('baseline.layout')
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
    layout.set_tree_collapsed(true)
  else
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
    layout.set_bottom_collapsed(true)
  end
  sync_winmin()
  frameclock.request('sidebar')
end

-- Hit test a click (getmousepos result) against both handles. On a hit, schedule
-- the matching toggle and return true so the router swallows the click.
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
      vim.schedule(key == 'tree' and toggle_tree or toggle_bottom)
      return true
    end
  end
  return false
end

-- Setup ----------------------------------------------------------------------

local function apply_hl()
  api.nvim_set_hl(0, 'SidebarToggle', { fg = M.config.icon_fg, bg = 'NONE', bold = true })
end

function M.setup()
  apply_hl()
  -- Remember the session's window-minimums so sync_winmin can restore them once
  -- both panels are open again (we drop them to 0 only while collapsed).
  saved_winmin.w = vim.o.winminwidth
  saved_winmin.h = vim.o.winminheight
  frameclock.register('sidebar', function()
    pcall(paint_buttons)
  end)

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
