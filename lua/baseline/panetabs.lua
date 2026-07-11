-- Per-pane buffer tabs with a 2-row "classic tab" look.
--
--   Row 1 (overlay): ╭──────╮╭────╮                 <- on the free row ABOVE the pane
--   Row 2 (winbar):  │ a.lua ×││ b ×│ <celestial pattern fills the rest>
--
-- Row 2 is the native winbar (baseline.winbar applies one shared %{%...%}
-- expression WINDOW-LOCALLY to every content pane -- the global 'winbar' stays
-- empty so chrome windows like the tree can truly have no row -- and Neovim
-- evaluates it per-window, with vim.g.statusline_winid naming the window
-- being drawn -- see M.winbar below):
-- the tab sides + title + × close button, plus the heart/celestial pattern
-- filling the leftover width. Neovim genuinely RESERVES the winbar row, so the
-- pane's buffer text starts on the row below it -- nothing covers content.
--
-- Row 1 is a 1-row floating overlay on the row directly ABOVE the pane, which
-- is never content: for a pane stacked below another it is the blank
-- horizontal-separator row (fillchars horiz=' ', baseline.banners), and for a
-- pane at the top edge it is the always-on blank tabline (showtabline=2, set
-- in M.setup). nvim_win_get_position includes the tabline row and
-- editor-relative floats may paint over it, so `position.row - 1` is always
-- that free row. This replaces the old scheme where row 2 was a float pinned
-- INSIDE the pane over its first text row, "reserved" by a virt_lines extmark
-- pad -- virtual lines above the topline aren't reliably rendered (and fight
-- terminal buffers entirely), so the float sat on real content.
--
-- Panes are tagged with a window-local role by baseline.layout:
--   'files' -> listed file buffers   (code pane)
--   'terms' -> terminal buffers       (the code column's bottom terminal pane)
-- Untagged panes fall back to the heart banner in the winbar.

local M = {}

M.config = {
  fg = '#ff5f87', -- inactive tab + pattern fill colour
  active = '#ff6600', -- active tab
  close = '#ff5555', -- × button
  grab = '#ffd24a', -- tab currently being drag-reordered ('lifted') -- eases
  -- from `grab_peak` down to this on each slot hop, so switches feel smoothed.
  grab_peak = '#ffffff',
  fill = '♡──', -- repeated to fill row 2 beside the tabs (2 dashes per gap:
  -- terminal cells are ~2x taller than wide, so a single dash reads shorter
  -- than the single-row '│' used in banners.lua's vertical separators)
  -- Inset the tabs by this many display columns, so the separator pattern shows
  -- to their LEFT too (a small gap from the pane edge before the first tab),
  -- matching the trailing fill. 0 = tabs flush against the left edge.
  lead = 4,
}

local TL, TR, TOP, SIDE, CLOSE = '╭', '╮', '─', '│', '×'

local function dw(s)
  return vim.fn.strdisplaywidth(s)
end

-- Escape statusline/winbar metacharacters in user-derived text (file names can
-- contain '%', which would otherwise start a winbar item).
local function esc(s)
  return (s:gsub('%%', '%%%%'))
end

-- Truncate/pad `s` to exactly `w` display columns.
local function trunc(s, w)
  local out, used = {}, 0
  for _, ch in ipairs(vim.fn.split(s, '\\zs')) do
    local cw = dw(ch)
    if used + cw > w then
      break
    end
    out[#out + 1], used = ch, used + cw
  end
  if used < w then
    out[#out + 1] = string.rep(' ', w - used)
  end
  return table.concat(out)
end

-- Truncate `s` to at most `w` display columns (multibyte-safe, unlike a byte
-- :sub), marking the cut with an ellipsis. Used both to cap titles at capture
-- time (24 cols) and to shrink labels further when a crowded row must fit.
local function fit_label(s, w)
  if dw(s) <= w then
    return s
  end
  if w <= 1 then
    return trunc(s, w)
  end
  return (trunc(s, w - 1):gsub('%s+$', '')) .. '…'
end

-- The tab fill (M.config.fill), repeated to `w` display columns.
local function pattern(w)
  if w <= 0 then
    return ''
  end
  local f = M.config.fill
  if not f or f == '' then
    return string.rep(' ', w)
  end
  return trunc(f:rep(math.ceil(w / math.max(1, dw(f)))), w)
end

-- Window/buffer tagging -----------------------------------------------------

-- Force a window's role, or false to opt it out of tabs entirely. Optional --
-- roles are normally auto-derived from the buffer (see role_of), so tabs appear
-- on every pane without tagging; this just overrides that.
function M.set_role(win, role)
  if role == nil then
    -- Drop the override so the role auto-derives from the buffer again.
    pcall(vim.api.nvim_win_del_var, win, 'pane_tabs')
  else
    pcall(vim.api.nvim_win_set_var, win, 'pane_tabs', role)
  end
end

-- A pane's role is derived from the buffer it currently shows, so tabs appear
-- automatically on every normal pane (and any split opened later):
--   terminal buffer          -> 'terms'  (terminal tabs)
--   normal file buffer ('')  -> 'files'  (file tabs)
--   anything else            -> nil      (no tabs)
-- "Anything else" covers floats (our overlays, telescope, noice) and special
-- buffers -- the file tree, help, quickfix, prompts -- which all carry a
-- non-empty buftype. set_role overrides this (a role string, or false to opt
-- out).
local function role_of(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return nil
  end
  local ok, override = pcall(vim.api.nvim_win_get_var, win, 'pane_tabs')
  if ok and override ~= nil then
    return override or nil -- string forces a role; false opts out
  end
  if vim.api.nvim_win_get_config(win).relative ~= '' then
    return nil
  end
  local bt = vim.bo[vim.api.nvim_win_get_buf(win)].buftype
  if bt == 'terminal' then
    return 'terms'
  end
  if bt ~= '' then
    return nil
  end
  return 'files'
end

function M.exclude_buf(buf)
  pcall(vim.api.nvim_buf_set_var, buf, 'pane_tabs_exclude', true)
end

local function excluded(buf)
  local ok, v = pcall(vim.api.nvim_buf_get_var, buf, 'pane_tabs_exclude')
  return ok and v == true
end

-- Explicit per-role tab order (role -> {bufnr, ...}), so tabs can be dragged
-- into an arbitrary order. Without it, order would be implicit buffer-number
-- (creation) order -- fine until you want to reorder. buffers_for reconciles it
-- against the live buffer set on every call: known buffers keep their slot,
-- newly opened ones append, closed ones drop out. M._drag_reorder rewrites it.
local order = {}

local function buffers_for(role)
  local want = role == 'terms' and 'terminal' or ''
  local set, raw = {}, {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_loaded(b)
      and vim.bo[b].buflisted
      and vim.bo[b].buftype == want
      and not excluded(b)
    then
      set[b] = true
      raw[#raw + 1] = b -- buffer-number order: the slot for not-yet-ordered tabs
    end
  end
  local out, seen = {}, {}
  for _, b in ipairs(order[role] or {}) do
    if set[b] and not seen[b] then
      out[#out + 1], seen[b] = b, true
    end
  end
  for _, b in ipairs(raw) do -- append tabs opened since the last reconcile
    if not seen[b] then
      out[#out + 1], seen[b] = b, true
    end
  end
  order[role] = out
  return out
end

-- Terminal tab titles: what the terminal is DOING, like a real terminal's tabs.
-- b:term_title carries the running program's title (OSC 0/2, or the shell's
-- foreground-process reporting); when nothing has set one it just echoes the
-- term://cwd//pid:cmd buffer name, in which case we fall back to the launch
-- command's basename. Labels are served from this cache, refreshed by a 1s
-- poll in setup() (Neovim fires no event on term_title changes) -- a TUI
-- rewriting its title every frame moves the tab at most once a second, which
-- is why reading term_title live used to be avoided as flicker-prone.
local term_labels = {}

local function term_label(buf)
  local title = vim.b[buf].term_title
  if type(title) == 'string' and not title:match('^term://') then
    title = title:gsub('%c', ''):gsub('^%s+', ''):gsub('%s+$', '')
    if title ~= '' then
      return fit_label(title, 24)
    end
  end
  local cmd = vim.api.nvim_buf_get_name(buf):match('//%d+:(.+)$')
  if cmd and cmd ~= '' then
    return fit_label(vim.fn.fnamemodify((cmd:gsub('%s.*$', '')), ':t'), 24)
  end
  return 'term'
end

local function label(buf, role)
  if role == 'terms' then
    local l = term_labels[buf]
    if not l then
      l = term_label(buf)
      term_labels[buf] = l
    end
    return l
  end
  local name = vim.api.nvim_buf_get_name(buf)
  return name == '' and '[No Name]' or vim.fn.fnamemodify(name, ':t')
end

-- Rendering -----------------------------------------------------------------

-- Build both rows for window `win`. Returns:
--   tops  : {text, hl} plain-text row 1 (the ╭──╮ outlines) with
--           {byte0, byte1, group} highlight ranges, painted into the overlay
--   bodies: winbar string for row 2 (inline %#..# highlights)
--   clicks: {d0, d1, x0, x1, buf} display-column ranges per tab (0-based), row 2
-- Overflow handling ----------------------------------------------------------

-- Display columns of per-tab chrome around the label: '│ ' + ' × │'.
local TAB_PAD = 6
-- Crowded tabs shrink together (Chrome-style) down to this many label columns;
-- below that the strip scrolls around the active tab instead.
local MIN_LABEL = 6

-- Edge indicator for `n` tabs hidden off the left (dir -1) / right (dir 1).
local function ind_text(n, dir)
  return dir < 0 and (' ‹' .. n .. ' ') or (' ' .. n .. '› ')
end

-- Drag-reorder animation state (set by the router, read by build/the frameclock
-- pulse painter). `grabbed` is the buffer being carried -- it renders in the
-- 'lifted' PaneTabGrab colour instead of the usual active/inactive one, so you
-- can see which tab is switching slots. `grab_pulse` is when it last hopped to a
-- new slot; the painter eases PaneTabGrab's colour from grab_peak back to grab
-- over GRAB_PULSE_MS so each hop reads as a soft settle rather than a hard flip.
-- `grab_fg` is the eased colour of the current frame; it's folded into the tops
-- overlay's repaint signature so row 1 (the float) redraws in lockstep with row
-- 2 (the winbar) as the colour changes, instead of the sig-gated float freezing
-- on a colour-only change while the winbar animates.
local grabbed = nil
local grab_pulse = 0
local grab_fg = nil
local GRAB_PULSE_MS = 140

local function build(win, role, width)
  local cur = vim.api.nvim_win_get_buf(win)
  local top, thl, bodies, clicks = {}, {}, {}, {}
  local disp, tb = 0, 0 -- display column / tops byte cursor
  local bufs = buffers_for(role)
  local labels, widths, natural = {}, {}, 0
  for i, b in ipairs(bufs) do
    labels[i] = label(b, role)
    widths[i] = dw(labels[i])
    natural = natural + widths[i] + TAB_PAD
  end

  -- Inset the tabs by config.lead columns so they start part way in, framed by
  -- the separator pattern. Row 1 (the tab-tops row) gets plain spaces -- it never
  -- carries the pattern -- while row 2 (the title row) gets the celestial fill,
  -- so the pattern shows to the LEFT of the tabs just as it does to their right.
  -- The inset is the FIRST thing overflow eats: it gives way column-for-column
  -- to keep the tabs at natural width, and labels only start shrinking once
  -- it's gone.
  local lead = math.min(M.config.lead or 0, math.max(0, width - natural))
  if lead > 0 then
    top[#top + 1] = string.rep(' ', lead)
    tb = lead
    bodies[#bodies + 1] = '%#PaneTabFill#' .. esc(pattern(lead))
    disp = lead
  end
  local avail = width - lead

  -- Shrink to fit: the largest per-label cap at which every tab still fits.
  -- Crowding narrows ALL tabs together before anything gets hidden.
  local cap = 0
  for _, w in ipairs(widths) do
    cap = math.max(cap, w)
  end
  local function fits(c)
    local t = 0
    for _, w in ipairs(widths) do
      t = t + math.min(w, c) + TAB_PAD
    end
    return t <= avail
  end
  while cap > MIN_LABEL and not fits(cap) do
    cap = cap - 1
  end

  -- Scroll window: when even minimum-width tabs overflow, show a contiguous
  -- run around the active tab and put hidden-count indicators at the edges.
  -- Grown a tab at a time on alternating sides so the active tab stays roughly
  -- centred; every candidate is costed WITH the indicators it would need, so
  -- the finished strip never exceeds the pane.
  local first, last = 1, #bufs
  if #bufs > 0 and not fits(cap) then
    local idx = 1
    for i, b in ipairs(bufs) do
      if b == cur then
        idx = i
        break
      end
    end
    local function used(f, l)
      local t = 0
      for i = f, l do
        t = t + math.min(widths[i], cap) + TAB_PAD
      end
      if f > 1 then
        t = t + dw(ind_text(f - 1, -1))
      end
      if l < #bufs then
        t = t + dw(ind_text(#bufs - l, 1))
      end
      return t
    end
    first, last = idx, idx
    local grew = true
    while grew do
      grew = false
      if last < #bufs and used(first, last + 1) <= avail then
        last, grew = last + 1, true
      end
      if first > 1 and used(first - 1, last) <= avail then
        first, grew = first - 1, true
      end
    end
    -- Degenerate pane: even the lone active tab (plus indicators) overflows at
    -- MIN_LABEL, so squeeze its label below the usual floor rather than clip.
    while cap > 1 and used(first, last) > avail do
      cap = cap - 1
    end
  end

  -- '‹N' hidden-count indicator (clickable: steps to the previous tab).
  if first > 1 then
    local t = ind_text(first - 1, -1)
    local cell = string.rep(' ', dw(t))
    top[#top + 1] = cell
    tb = tb + #cell
    bodies[#bodies + 1] = '%#PaneTabMore#' .. esc(t)
    clicks[#clicks + 1] = { d0 = disp, d1 = disp + dw(t), nav = -1 }
    disp = disp + dw(t)
  end

  for i = first, last do
    local b = bufs[i]
    local g = b == grabbed and 'PaneTabGrab' or (b == cur and 'PaneTabTop' or 'PaneTabTopNC')
    local name = ' ' .. fit_label(labels[i], cap) .. ' '
    local body = name .. CLOSE .. ' ' -- ' name × '
    local bw = dw(body)

    -- Row 1: ╭───────╮
    local cell = TL .. string.rep(TOP, bw) .. TR
    top[#top + 1] = cell
    thl[#thl + 1] = { tb, tb + #cell, g }
    tb = tb + #cell

    -- Row 2: │ name × │
    bodies[#bodies + 1] = '%#' .. g .. '#' .. SIDE .. esc(name)
      .. '%#PaneTabClose#' .. CLOSE .. '%#' .. g .. '# ' .. SIDE

    -- Click ranges (display columns, 0-based)
    local xd = disp + dw(SIDE) + dw(name)
    clicks[#clicks + 1] = { d0 = disp, d1 = disp + bw + 2, x0 = xd, x1 = xd + dw(CLOSE), buf = b }

    disp = disp + bw + 2
  end

  -- 'N›' hidden-count indicator (clickable: steps to the next tab).
  if last < #bufs then
    local t = ind_text(#bufs - last, 1)
    local cell = string.rep(' ', dw(t))
    top[#top + 1] = cell
    tb = tb + #cell
    bodies[#bodies + 1] = '%#PaneTabMore#' .. esc(t)
    clicks[#clicks + 1] = { d0 = disp, d1 = disp + dw(t), nav = 1 }
    disp = disp + dw(t)
  end

  -- Fill the leftover width with the celestial pattern (row 2 only).
  local fill = pattern(width - disp)
  if fill ~= '' then
    bodies[#bodies + 1] = '%#PaneTabFill#' .. esc(fill)
  end
  bodies[#bodies + 1] = '%#WinBar#'

  return { text = table.concat(top), hl = thl }, table.concat(bodies), clicks
end

-- State for the row-1 overlays and the row-2 click ranges. `tops` maps a
-- content window to its overlay {win, buf, sig}; `clicks` maps a content
-- window to the display-column ranges of the tabs its winbar currently shows
-- (refreshed both by M.winbar and by the overlay redraw).
local frameclock = require('baseline.frameclock')
local ns = vim.api.nvim_create_namespace('panetabs_tops')
local ov = { tops = {}, clicks = {}, in_redraw = false }

-- Winbar component baseline.winbar calls: the tab title row for tagged panes,
-- else the heart banner. `win` defaults to the current window; baseline.winbar
-- passes vim.g.statusline_winid explicitly since during winbar evaluation
-- that's the window being drawn, not necessarily the focused one.
function M.winbar(win)
  win = win or vim.api.nvim_get_current_win()
  local role = role_of(win)
  if role then
    local _, bodies, clicks = build(win, role, vim.api.nvim_win_get_width(win))
    ov.clicks[win] = clicks
    return bodies
  end
  ov.clicks[win] = nil
  return require('baseline.banners').winbar(win)
end

function M.is_tabbed(win)
  return role_of(win or vim.api.nvim_get_current_win()) ~= nil
end

-- Closing -------------------------------------------------------------------

-- The buffer to show once `buf` closes: the tab to its right, else the one to
-- its left (Chrome's behaviour). nil when `buf` isn't in the list.
local function neighbour(bufs, buf)
  for i, b in ipairs(bufs) do
    if b == buf then
      return bufs[i + 1] or bufs[i - 1]
    end
  end
end

function M.close_buf(win, buf, role)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  local is_term = vim.bo[buf].buftype == 'terminal'
  -- Unsaved file buffer: confirm before it's discarded (Chrome's "Leave site?").
  -- Without this, nvim_buf_delete below fails on the modified buffer and the
  -- pcall swallows it -- the tab just refuses to close with no explanation.
  if not is_term and vim.bo[buf].modified then
    local name = vim.api.nvim_buf_get_name(buf)
    name = name == '' and '[No Name]' or vim.fn.fnamemodify(name, ':t')
    local choice = vim.fn.confirm(('"%s" has unsaved changes.'):format(name), '&Save\n&Discard\n&Cancel', 3)
    if choice == 1 then -- Save, then close
      local ok, err = pcall(vim.api.nvim_buf_call, buf, function()
        vim.cmd('write')
      end)
      if not ok then
        vim.notify('Tab not closed -- save failed: ' .. tostring(err), vim.log.levels.WARN)
        return
      end
    elseif choice ~= 2 then -- anything but Discard (Cancel / dismissed): keep it
      return
    end
  end
  if vim.api.nvim_win_get_buf(win) == buf then
    local repl = neighbour(buffers_for(role), buf) or vim.api.nvim_create_buf(true, false)
    vim.api.nvim_win_set_buf(win, repl)
  end
  -- force when it's a terminal, or a still-modified buffer the user chose to Discard.
  pcall(vim.api.nvim_buf_delete, buf, { force = is_term or vim.bo[buf].modified })
  -- Repaint the tab rows NOW. The BufDelete autocmd (baseline.winbar) already
  -- fires a redrawstatus!, but BufDelete runs BEFORE the buffer leaves the list,
  -- so that pass still draws the closing tab; without this the tab lingers until
  -- the next incidental redraw (a keystroke, mouse move, or ~4s CursorHold).
  vim.cmd('redrawstatus!')
end

-- Keyboard navigation (Chrome-style) ----------------------------------------
--
-- These act on the tabs of whatever pane is focused -- the same per-pane buffer
-- lists the click router uses -- so the Chrome shortcuts (next/prev, jump-to-N,
-- close, new) drive whichever pane you're in (file pane or terminal pane).

-- The buffers shown as tabs in `win` (display order), the index of the one it
-- currently shows, and the pane's role. nil when `win` isn't a tabbed pane.
local function tabs_of(win)
  local role = role_of(win)
  if not role then
    return nil
  end
  local bufs = buffers_for(role)
  local cur = vim.api.nvim_win_get_buf(win)
  local idx
  for i, b in ipairs(bufs) do
    if b == cur then
      idx = i
      break
    end
  end
  return bufs, idx, role
end

-- Show `buf` in `win`. If it's a terminal and `win` is focused, resume insert so
-- typing keeps working (terminal panes are normally driven from terminal mode).
local function show(win, buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  pcall(vim.api.nvim_win_set_buf, win, buf)
  if vim.bo[buf].buftype == 'terminal' and win == vim.api.nvim_get_current_win() then
    vim.cmd('startinsert')
  end
end

-- Move `delta` tabs (wrapping) within the focused pane: -1 = previous, +1 = next.
function M.nav(delta)
  local win = vim.api.nvim_get_current_win()
  local bufs, idx = tabs_of(win)
  if not bufs or #bufs == 0 or not idx then
    return
  end
  show(win, bufs[((idx - 1 + delta) % #bufs) + 1])
end

-- Jump to the nth tab (1-based) of the focused pane; n == -1 means the last tab.
function M.goto_tab(n)
  local win = vim.api.nvim_get_current_win()
  local bufs = tabs_of(win)
  if not bufs then
    return
  end
  show(win, bufs[n == -1 and #bufs or n])
end

-- Close the focused pane's current tab (Chrome's Ctrl-W).
function M.close_current()
  local win = vim.api.nvim_get_current_win()
  M.close_buf(win, vim.api.nvim_get_current_buf(), role_of(win))
end

-- Open a new tab in the focused pane: a fresh interactive terminal (which
-- auto-runs `f`) in a terminal pane, otherwise a blank [No Name] file buffer
-- (Chrome's Ctrl-T).
function M.new_tab()
  local win = vim.api.nvim_get_current_win()
  local role = role_of(win)
  if not role then
    return
  end
  if role == 'terms' then
    vim.cmd('terminal')
    -- "Type" `f` into the new shell (send to the channel rather than
    -- `:terminal f`: that would run a non-interactive `shell -c` that skips
    -- the rc, so the alias wouldn't resolve and the shell wouldn't stay alive).
    local job = vim.b.terminal_job_id
    vim.defer_fn(function()
      pcall(vim.api.nvim_chan_send, job, 'f\n')
    end, 200)
    vim.cmd('startinsert')
  else
    vim.cmd('enew')
  end
end

-- Drag-to-reorder -------------------------------------------------------------

-- Move the dragged buffer to sit relative to whatever tab the mouse column
-- `col` is over, within `win`'s role. Idempotent in the mouse position: it
-- rebuilds the order by removing the dragged buffer and re-inserting it next to
-- the TARGET buffer (before/after by the target's midpoint), never by swapping
-- neighbours. So repeated drag events at one spot -- or events read against a
-- not-yet-repainted click strip -- all settle on the same order instead of
-- jittering back and forth. Returns true when the order actually changed.
function M._drag_reorder(win, role, buf, col)
  buffers_for(role) -- reconcile order[role] with the live buffer set first
  local target, mid
  for _, c in ipairs(ov.clicks[win] or {}) do
    if c.buf and col >= c.d0 and col < c.d1 then
      target, mid = c.buf, (c.d0 + c.d1) / 2
      break
    end
  end
  if not target or target == buf then
    return false
  end
  local without, ti = {}, nil
  for _, b in ipairs(order[role] or {}) do
    if b ~= buf then
      without[#without + 1] = b
      if b == target then
        ti = #without
      end
    end
  end
  if not ti then
    return false
  end
  table.insert(without, col >= mid and ti + 1 or ti, buf)
  order[role] = without
  return true
end

-- Click routing ---------------------------------------------------------------

-- Left-click router for the tab title row (wired as ONE global mapping in
-- M.setup). Row 2 lives in each tabbed pane's winbar, so a click there reports
-- the pane itself in getmousepos() with winrow == 1 (the winbar row) and
-- line == 0 (not on buffer text) -- crucially resolving to the pane UNDER THE
-- MOUSE, not the focused one, so tabs in unfocused panes work too. The click
-- column is matched against the ranges M.winbar cached for that pane.
--
-- Returns true when the click landed on a tab row (so the caller suppresses
-- the default click), false to let Neovim handle the click normally.
function M._click()
  local mp = vim.fn.getmousepos()
  local win = mp.winid
  if win == 0 or mp.winrow ~= 1 or mp.line ~= 0 then
    return false
  end
  local role = role_of(win)
  if not role then
    return false -- not a tabbed pane's winbar: default click behaviour
  end
  local col = mp.wincol - 1
  for _, c in ipairs(ov.clicks[win] or {}) do
    if col >= c.d0 and col < c.d1 then
      local buf, nav = c.buf, c.nav
      local close = not nav and col >= c.x0 and col < c.x1
      -- Defer the switch: this is called from an <expr> mapping, where changing
      -- the window/buffer is blocked by textlock (E565).
      vim.schedule(function()
        if not vim.api.nvim_win_is_valid(win) then
          return
        end
        if nav then
          -- Overflow indicator: focus the pane, then step one tab towards the
          -- hidden side (the scroll window follows the active tab).
          pcall(vim.api.nvim_set_current_win, win)
          M.nav(nav)
          return
        end
        if close then
          M.close_buf(win, buf, role)
        elseif vim.api.nvim_buf_is_valid(buf) then
          pcall(vim.api.nvim_win_set_buf, win, buf)
        end
        pcall(vim.api.nvim_set_current_win, win) -- focus the clicked pane
      end)
      break
    end
  end
  return true -- our tab row (even on the empty fill): swallow the default click
end

-- Row 1 floating overlay (the ╭──╮ tab tops) ---------------------------------

local function destroy_tops(cwin)
  local h = ov.tops[cwin]
  if h then
    if vim.api.nvim_win_is_valid(h.win) then
      pcall(vim.api.nvim_win_close, h.win, true)
    end
    ov.tops[cwin] = nil
  end
end

local function paint(buf, text, hl)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { text })
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(hl) do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, 0, h[1], { end_col = h[2], hl_group = h[3] })
  end
end

local function update_tops(cwin, role)
  local width = vim.api.nvim_win_get_width(cwin)
  local tops, _, clicks = build(cwin, role, width)
  ov.clicks[cwin] = clicks
  local pos = vim.api.nvim_win_get_position(cwin)
  -- The free row above the pane: the blank separator row for stacked panes,
  -- the blank tabline row (row 0) for top-edge panes.
  local row, col = pos[1] - 1, pos[2]
  if #clicks == 0 or width < 2 or row < 0 then
    destroy_tops(cwin)
    return
  end
  -- The overlay is only repainted when this signature changes. Fold in the
  -- highlight ranges, not just the outline text: reordering same-width tabs
  -- leaves the text (identical ╭──╮ cells) unchanged while moving the active
  -- colour to a different column, so text alone would skip the repaint and
  -- strand the active outline on the old tab. hl encodes each cell's group and
  -- position, so any active-tab move -- reorder OR plain tab switch -- shifts
  -- it. (Row 2's winbar carries inline highlights, so Neovim repaints it every
  -- redraw.) And when this pane shows the grabbed tab, fold in its live eased
  -- colour so a colour-only pulse frame still repaints the float in step with
  -- the winbar -- otherwise the group-name-based hlsig alone would be unchanged
  -- and row 1 would freeze while row 2 keeps animating.
  local hlsig, grabsig = {}, ''
  for _, x in ipairs(tops.hl) do
    hlsig[#hlsig + 1] = x[1] .. x[3]
  end
  if grabbed then
    for _, c in ipairs(clicks) do
      if c.buf == grabbed then
        grabsig = grab_fg or ''
        break
      end
    end
  end
  local sig = table.concat({ row, col, width, tops.text, table.concat(hlsig, ','), grabsig }, '|')
  local h = ov.tops[cwin]
  if h and vim.api.nvim_win_is_valid(h.win) then
    if h.sig ~= sig then
      pcall(vim.api.nvim_win_set_config, h.win, {
        relative = 'editor',
        row = row,
        col = col,
        width = width,
        height = 1,
      })
      paint(h.buf, tops.text, tops.hl)
      h.sig = sig
    end
    return
  end
  destroy_tops(cwin)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  paint(buf, tops.text, tops.hl)
  local ok, win = pcall(vim.api.nvim_open_win, buf, false, {
    relative = 'editor',
    row = row,
    col = col,
    width = width,
    height = 1,
    focusable = false, -- clicks live on the winbar row; this row has none
    zindex = 35,
    style = 'minimal',
    noautocmd = true,
  })
  if ok then
    vim.wo[win].winhighlight = 'Normal:PaneTabBar'
    ov.tops[cwin] = { win = win, buf = buf, sig = sig }
  end
end

local function redraw()
  local seen = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative == '' and role_of(win) then
      seen[win] = true
      update_tops(win, role_of(win))
    end
  end
  for cwin in pairs(ov.tops) do
    if not seen[cwin] then
      destroy_tops(cwin)
    end
  end
  for cwin in pairs(ov.clicks) do
    if not seen[cwin] then
      ov.clicks[cwin] = nil
    end
  end
end

local function schedule()
  -- ov.in_redraw: update_tops can fire layout autocmds that re-enter here; the
  -- running pass captures the final state, so there is nothing to queue.
  if ov.in_redraw then
    return
  end
  -- The shared frame clock coalesces the whole layout-event burst into one
  -- sig-checked redraw per ~60fps frame, in lockstep with the banner hearts on
  -- the same clock, so the tab tops track a live drag without trailing the panes.
  frameclock.request('panetabs')
end

-- Repaint BOTH tab rows in one operation so they never diverge: row 1 (the
-- float outlines) via redraw(), row 2 (the winbar bodies) via redrawstatus!.
-- Both resolve the same highlight groups, so painting them together keeps the
-- colour identical. Used by the grab-pulse frames and on drop. Must run outside
-- <expr>/textlock (redraw() opens/configures floats) -- callers vim.schedule it.
local function repaint_all()
  ov.in_redraw = true
  pcall(redraw)
  ov.in_redraw = false
  vim.cmd('redrawstatus!')
end

-- Grab-pulse easing ----------------------------------------------------------

local function hex_rgb(h)
  return tonumber(h:sub(2, 3), 16), tonumber(h:sub(4, 5), 16), tonumber(h:sub(6, 7), 16)
end

-- `a` and `b` are '#rrggbb'; blend towards `b` by `t` in [0,1].
local function mix(a, b, t)
  local ar, ag, ab = hex_rgb(a)
  local br, bg, bb = hex_rgb(b)
  return string.format(
    '#%02x%02x%02x',
    math.floor(ar + (br - ar) * t + 0.5),
    math.floor(ag + (bg - ag) * t + 0.5),
    math.floor(ab + (bb - ab) * t + 0.5)
  )
end

-- One frame of the grabbed tab's colour ease: interpolate PaneTabGrab from
-- grab_peak (at the moment of a hop) down to grab, easing out, then repaint
-- BOTH rows together (repaint_all) so the outline and the body always show the
-- same colour. grab_fg is published first so the tops overlay's signature picks
-- up this frame's colour and actually repaints. Re-arms itself until it
-- settles; a fresh hop restarts it by bumping grab_pulse.
local function grab_tick()
  if not grabbed then
    return
  end
  local t = math.min(1, (vim.uv.now() - grab_pulse) / GRAB_PULSE_MS)
  local eased = 1 - (1 - t) * (1 - t) -- easeOut
  grab_fg = mix(M.config.grab_peak, M.config.grab, eased)
  vim.api.nvim_set_hl(0, 'PaneTabGrab', { fg = grab_fg, bg = 'NONE', bold = true })
  repaint_all()
  if t < 1 then
    frameclock.request('panetabs_grab') -- keep animating until it settles
  end
end

-- Setup ---------------------------------------------------------------------

local function apply_hl()
  local c = M.config
  vim.api.nvim_set_hl(0, 'PaneTabTop', { fg = c.active, bg = 'NONE', bold = true })
  vim.api.nvim_set_hl(0, 'PaneTabTopNC', { fg = c.fg, bg = 'NONE' })
  vim.api.nvim_set_hl(0, 'PaneTabGrab', { fg = c.grab, bg = 'NONE', bold = true })
  vim.api.nvim_set_hl(0, 'PaneTabClose', { fg = c.close, bg = 'NONE', bold = true })
  vim.api.nvim_set_hl(0, 'PaneTabFill', { fg = c.fg, bg = 'NONE', bold = true })
  vim.api.nvim_set_hl(0, 'PaneTabMore', { fg = c.active, bg = 'NONE', bold = true })
  vim.api.nvim_set_hl(0, 'PaneTabBar', { bg = 'NONE' })
end

function M.setup()
  apply_hl()
  -- in_redraw guards against update_tops' autocmds re-entering schedule() while
  -- this pass runs (see schedule); the clock itself already serialises frames.
  frameclock.register('panetabs', function()
    ov.in_redraw = true
    pcall(redraw)
    ov.in_redraw = false
  end)
  -- The grabbed-tab colour ease rides the same clock, so its frames coalesce
  -- with the tab-tops repaints instead of running on a separate timer phase.
  frameclock.register('panetabs_grab', function()
    pcall(grab_tick)
  end)

  -- Every pane needs a free (non-content) row directly ABOVE it for the tab
  -- tops overlay: stacked panes have the blank horizontal-separator row
  -- (fillchars horiz=' ', baseline.banners), and top-edge panes get one from
  -- an always-on blank tabline. This overrides baseline.base's showtabline=0.
  -- With the tabline visible, nvim_win_get_position includes its row (a top
  -- pane sits at row 1), so update_tops' `pos.row - 1` lands on the tabline
  -- for top panes -- and editor-relative floats may paint over that row.
  vim.o.showtabline = 2
  vim.o.tabline = ' ' -- blank: no tab-page labels; TabLineFill is transparent

  local group = vim.api.nvim_create_augroup('PaneTabs', { clear = true })
  vim.api.nvim_create_autocmd('ColorScheme', {
    group = group,
    callback = function()
      apply_hl()
      schedule()
    end,
  })
  vim.api.nvim_create_autocmd({
    'BufWinEnter',
    'BufEnter',
    'WinResized',
    'VimResized',
    'WinNew',
    'WinClosed',
    'TabEnter',
    'BufAdd',
    'BufDelete',
    'TermOpen',
    'BufWritePost',
  }, { group = group, callback = schedule })

  -- Terminal-title watcher: term_title changes fire no autocmd, so poll the
  -- label cache once a second and repaint (tops overlay via the frameclock,
  -- title row via redrawstatus) ONLY when a label actually changed. Buffers
  -- that vanished are dropped from the cache on the same pass.
  local title_timer = vim.uv.new_timer()
  title_timer:start(
    1000,
    1000,
    vim.schedule_wrap(function()
      local changed, seen = false, {}
      for _, b in ipairs(buffers_for('terms')) do
        seen[b] = true
        local l = term_label(b)
        if term_labels[b] ~= l then
          term_labels[b] = l
          changed = true
        end
      end
      for b in pairs(term_labels) do
        if not seen[b] then
          term_labels[b] = nil
        end
      end
      if changed then
        schedule()
        vim.cmd('redrawstatus!')
      end
    end)
  )

  -- THE global left-button router. Every clickable UI region is handled here,
  -- in one mapping: two modules each mapping <LeftMouse> globally would clobber
  -- each other (last setup wins), which is how the portrait's map used to
  -- silently disable tab clicks or vice versa. <expr> so we can fall through to
  -- a normal click (return the key) when the mouse isn't over any of our UI;
  -- buffer-local maps (nvim-tree etc.) still take precedence over this. Mapped
  -- in terminal-mode too so the terminal pane's tabs are clickable while typing
  -- (the click drops the terminal to normal mode; press i/a to resume).
  --
  -- Regions, in priority order:
  --  * The portrait pane doubles as a BUTTON: left-clicking it toggles live
  --    Claude-edit playback (baseline.follow / the statusline's "live:"
  --    indicator) instead of focusing the pane.
  --  * The tab title rows (M._click).
  --  * A click that falls through and lands in ANY terminal pane (Claude, the
  --    bottom shell, all of them) auto-enters terminal-mode, so clicking a
  --    terminal always drops you straight into typing
  --    rather than normal mode. Deferred via vim.schedule: the native
  --    '<LeftMouse>' return still has to move focus/cursor there first, and
  --    textlock blocks startinsert inline anyway. Plain single clicks only:
  --    double-clicks must keep their default word-select behaviour there.
  --
  -- Multi-clicks (<2-LeftMouse>...) route through the same handler: rapid
  -- clicking the portrait or a tab arrives as those keys, and their DEFAULT
  -- behaviour is select-word/line -- i.e. surprise visual mode.
  --
  -- `swallowed` tracks a press we consumed, so the <LeftDrag>/<LeftRelease>
  -- maps below can swallow the REST of that gesture too. The press being eaten
  -- doesn't stop Neovim delivering the drag events, and their default would
  -- start a visual selection from the 1-cell wiggle almost every click ships
  -- with. A press that fell through clears the flag, so dragging in pane
  -- content still selects text normally.
  --
  -- A press consumed on a tab TITLE row additionally arms `drag`, one of two
  -- kinds by where on the row it landed:
  --  * kind='reorder' -- pressed a tab body: dragging slides that tab among its
  --    siblings (Chrome-style), rewriting the pane's tab order in M._drag_reorder.
  --  * kind='resize'  -- pressed the empty fill / overflow indicators: dragging
  --    moves the pane's top boundary, matching the native separator drag you
  --    already get on the tab-tops row directly above it. {win, row} = the
  --    grabbed pane plus the last mouse screen row handled, so a wiggle within
  --    one cell schedules nothing.
  local swallowed = false
  local drag = nil
  local function route(key)
    local mp = vim.fn.getmousepos()
    drag = nil
    -- The tree-column collapse handle sits on the tree|code separator; it hit-
    -- tests by screen coordinate (not winid), so check it before the winid-based
    -- regions below. On a hit it schedules the toggle and we swallow the click.
    if require('baseline.sidebar').click(mp) then
      swallowed = true
      return ''
    end
    if
      mp.winid ~= 0
      and vim.api.nvim_win_is_valid(mp.winid)
      and vim.bo[vim.api.nvim_win_get_buf(mp.winid)].filetype == 'portrait'
    then
      -- Toggle scheduled out of the expr context (expr evaluation runs under
      -- textlock); consume the click so focus never lands on the portrait.
      vim.schedule(function()
        require('baseline.follow').toggle()
      end)
      swallowed = true
      return ''
    end
    if M._click() then
      swallowed = true
      -- Arm the gesture. A press on a tab BODY grabs that tab for a drag-
      -- reorder; a press on the empty fill (or the ‹N›/N› overflow indicators)
      -- grabs the pane's top boundary for a resize, exactly as before.
      local role = role_of(mp.winid)
      local grab
      if role and mp.winrow == 1 and mp.line == 0 then
        local col = mp.wincol - 1
        for _, c in ipairs(ov.clicks[mp.winid] or {}) do
          if c.buf and col >= c.d0 and col < c.d1 then
            grab = c.buf
            break
          end
        end
      end
      if grab then
        drag = { kind = 'reorder', win = mp.winid, role = role, buf = grab }
        -- Light it up as 'grabbed' straight away, pulsing in from grab_peak. The
        -- pulse painter recolours and repaints both rows together each frame.
        grabbed, grab_pulse = grab, vim.uv.now()
        vim.schedule(function()
          frameclock.request('panetabs_grab')
        end)
      else
        drag = { kind = 'resize', win = mp.winid, row = mp.screenrow }
      end
      return ''
    end
    swallowed = false
    if
      key == '<LeftMouse>'
      and mp.winid ~= 0
      and vim.api.nvim_win_is_valid(mp.winid)
      and vim.bo[vim.api.nvim_win_get_buf(mp.winid)].buftype == 'terminal'
    then
      vim.schedule(function()
        if vim.api.nvim_win_is_valid(mp.winid) and vim.api.nvim_get_current_win() == mp.winid then
          vim.cmd('startinsert')
        end
      end)
    end
    return key
  end
  for _, key in ipairs({ '<LeftMouse>', '<2-LeftMouse>', '<3-LeftMouse>', '<4-LeftMouse>' }) do
    vim.keymap.set({ 'n', 'i', 'v', 't' }, key, function()
      return route(key)
    end, { expr = true, desc = 'Left-click router (portrait / pane tabs / Claude)' })
  end
  vim.keymap.set({ 'n', 'i', 'v', 't' }, '<LeftDrag>', function()
    if not swallowed then
      return '<LeftDrag>'
    end
    local mp = vim.fn.getmousepos()
    if drag and drag.kind == 'reorder' then
      -- Track by ABSOLUTE screen column, not the window under the mouse: once a
      -- tab is grabbed, only horizontal position matters, so you can slide it
      -- while the pointer wanders off the tab row (into the pane body, above it,
      -- anywhere) -- exactly like dragging a browser tab. screencol is 1-based
      -- absolute; the pane's display column 0 sits at its window's left edge.
      if vim.api.nvim_win_is_valid(drag.win) then
        local wcol = vim.api.nvim_win_get_position(drag.win)[2]
        local width = vim.api.nvim_win_get_width(drag.win)
        local col = mp.screencol - 1 - wcol
        if col >= 0 and col < width then
          local dwin, drole, dbuf = drag.win, drag.role, drag.buf
          -- Deferred: rewriting order + redrawing is blocked under <expr> textlock.
          vim.schedule(function()
            if vim.api.nvim_win_is_valid(dwin) and M._drag_reorder(dwin, drole, dbuf, col) then
              -- Restart the ease from the peak; the pulse painter repaints both
              -- rows (new order AND settling colour) in lockstep from here.
              grab_pulse = vim.uv.now()
              frameclock.request('panetabs_grab')
            end
          end)
        end
      end
    elseif drag and mp.screenrow ~= drag.row then
      drag.row = mp.screenrow
      local win, row = drag.win, mp.screenrow
      -- Deferred: moving window boundaries is blocked inside an <expr> mapping.
      vim.schedule(function()
        if not vim.api.nvim_win_is_valid(win) then
          return
        end
        local above = vim.api.nvim_win_call(win, function()
          return vim.fn.win_getid(vim.fn.winnr('k'))
        end)
        if above == 0 or above == win then
          return -- top-edge pane: no boundary above to move
        end
        -- Put the grabbed title row on the mouse's screen row: the boundary
        -- above the pane sits one row higher, and nvim_win_get_position's
        -- 0-based row IS that boundary's 1-based screen row. Computed as an
        -- absolute target, not a delta, so a drag past the min-height clamp
        -- doesn't accumulate error on the way back.
        vim.fn.win_move_statusline(above, row - 1 - vim.api.nvim_win_get_position(win)[1])
      end)
    end
    return ''
  end, { expr = true, desc = 'Swallow drags: tab body reorders, empty row resizes' })
  vim.keymap.set({ 'n', 'i', 'v', 't' }, '<LeftRelease>', function()
    drag = nil
    if grabbed then
      -- Drop the tab: it reverts to the normal active/inactive colour. Repaint
      -- both rows together so neither lags the other on the way back.
      grabbed, grab_fg = nil, nil
      vim.schedule(repaint_all)
    end
    if swallowed then
      swallowed = false
      return ''
    end
    return '<LeftRelease>'
  end, { expr = true, desc = 'Swallow releases of consumed clicks' })

  vim.keymap.set('n', '<leader>bd', function()
    local w = vim.api.nvim_get_current_win()
    M.close_buf(w, vim.api.nvim_get_current_buf(), role_of(w))
  end, { desc = 'Close current buffer/tab' })

  -- Chrome-style tab shortcuts, on the focused pane's tabs. Mapped in both normal
  -- and terminal mode ({'n','t'}) so they work whichever pane you're in -- file
  -- panes (normal mode) and the Claude/shell terminal panes (terminal mode). The
  -- work is deferred via vim.schedule: from a terminal-mode mapping, switching the
  -- buffer/window inline can hit textlock, and scheduling also lets terminal mode
  -- settle before we (maybe) startinsert into the newly shown terminal.
  local function map(lhs, fn, desc)
    vim.keymap.set({ 'n', 't' }, lhs, function()
      vim.schedule(fn)
    end, { desc = desc })
  end

  -- Next / previous tab: Ctrl-Tab / Ctrl-Shift-Tab, plus Ctrl-PageDown/PageUp
  -- (the same Chrome bindings, and more reliably distinguishable in terminals).
  map('<C-Tab>', function() M.nav(1) end, 'Next tab (Chrome)')
  map('<C-S-Tab>', function() M.nav(-1) end, 'Previous tab (Chrome)')
  map('<C-PageDown>', function() M.nav(1) end, 'Next tab (Chrome)')
  map('<C-PageUp>', function() M.nav(-1) end, 'Previous tab (Chrome)')

  -- Ctrl-1..8 jump to that tab; Ctrl-9 jumps to the last tab (Chrome behaviour).
  for n = 1, 8 do
    map('<C-' .. n .. '>', function() M.goto_tab(n) end, 'Go to tab ' .. n .. ' (Chrome)')
  end
  map('<C-9>', function() M.goto_tab(-1) end, 'Go to last tab (Chrome)')

  -- Close / new tab: Ctrl-W / Ctrl-T (full parity -- in terminal panes this
  -- shadows the shell's Ctrl-W word-erase and any TUI Ctrl-T).
  map('<C-w>', function() M.close_current() end, 'Close tab (Chrome)')
  map('<C-t>', function() M.new_tab() end, 'New tab (Chrome)')

  schedule()
end

return M
