-- Bottom row + mode block.
--
--   * Native global statusline (laststatus=3): the heart separator pattern
--     filling the whole row, with the "live:" indicator tucked against the
--     bottom-right corner heart. Both ends of the row are hearts, so the
--     left/right edge columns (baseline.banners) close into frame corners.
--   * Mode block (NORMAL/INSERT/...): a 1-row overlay float pinned to the
--     bottom-left corner of whichever window is FOCUSED -- on the divider row
--     below it, or on the statusline row itself when the window sits at the
--     bottom of the screen. Same pooled-float technique as baseline.banners;
--     repaints ride the shared frame clock (baseline.frameclock) so the block
--     tracks border drags in lockstep with the separators.
--
-- (Replaces lualine.nvim -- see git history / lua/plugins/ui.lua before this
-- file for why lualine's heart-fill component needed a measuring/caching dance
-- that this native version doesn't.)

local M = {}

-- vim.fn.mode(1) short codes -> {label, highlight group}. Not exhaustive of
-- every obscure code; anything missing falls back to the code itself
-- upper-cased under the normal-mode colour (see mode_info).
local MODES = {
  n = { 'NORMAL', 'StatuslineNormal' },
  no = { 'O-PENDING', 'StatuslineNormal' },
  nov = { 'O-PENDING', 'StatuslineNormal' },
  noV = { 'O-PENDING', 'StatuslineNormal' },
  ['no\22'] = { 'O-PENDING', 'StatuslineNormal' },
  niI = { 'NORMAL', 'StatuslineNormal' },
  niR = { 'NORMAL', 'StatuslineNormal' },
  niV = { 'NORMAL', 'StatuslineNormal' },
  nt = { 'NORMAL', 'StatuslineNormal' },
  ntT = { 'NORMAL', 'StatuslineNormal' },
  v = { 'VISUAL', 'StatuslineVisual' },
  vs = { 'VISUAL', 'StatuslineVisual' },
  V = { 'V-LINE', 'StatuslineVisual' },
  Vs = { 'V-LINE', 'StatuslineVisual' },
  ['\22'] = { 'V-BLOCK', 'StatuslineVisual' },
  ['\22s'] = { 'V-BLOCK', 'StatuslineVisual' },
  s = { 'SELECT', 'StatuslineVisual' },
  S = { 'S-LINE', 'StatuslineVisual' },
  ['\19'] = { 'S-BLOCK', 'StatuslineVisual' },
  i = { 'INSERT', 'StatuslineInsert' },
  ic = { 'INSERT', 'StatuslineInsert' },
  ix = { 'INSERT', 'StatuslineInsert' },
  R = { 'REPLACE', 'StatuslineReplace' },
  Rc = { 'REPLACE', 'StatuslineReplace' },
  Rx = { 'REPLACE', 'StatuslineReplace' },
  Rv = { 'V-REPLACE', 'StatuslineReplace' },
  Rvc = { 'V-REPLACE', 'StatuslineReplace' },
  c = { 'COMMAND', 'StatuslineCommand' },
  cv = { 'EX', 'StatuslineCommand' },
  ce = { 'EX', 'StatuslineCommand' },
  r = { 'PROMPT', 'StatuslineCommand' },
  rm = { 'MORE', 'StatuslineCommand' },
  ['r?'] = { 'CONFIRM', 'StatuslineCommand' },
  ['!'] = { 'SHELL', 'StatuslineCommand' },
  t = { 'TERMINAL', 'StatuslineInsert' },
}

local theme = require('baseline.theme')

local function apply_hl()
  local c = theme.palette
  -- No background: the mode block reads by font colour alone (each mode keeps
  -- the colour that used to be its block background).
  vim.api.nvim_set_hl(0, 'StatuslineNormal', { bg = 'NONE', fg = c.dark_red, bold = true })
  vim.api.nvim_set_hl(0, 'StatuslineInsert', { bg = 'NONE', fg = c.orange, bold = true })
  vim.api.nvim_set_hl(0, 'StatuslineVisual', { bg = 'NONE', fg = c.purple, bold = true })
  vim.api.nvim_set_hl(0, 'StatuslineReplace', { bg = 'NONE', fg = c.yellow, bold = true })
  vim.api.nvim_set_hl(0, 'StatuslineCommand', { bg = 'NONE', fg = c.yellow, bold = true })
  vim.api.nvim_set_hl(0, 'StatuslineHeart', { fg = c.pink, bg = 'NONE', bold = true })
  -- "live:" indicator (Claude edit playback, baseline.follow): heart pink when
  -- on, dimmed to the dark mode-block red when off.
  vim.api.nvim_set_hl(0, 'StatuslineLiveOn', { fg = c.pink, bg = 'NONE', bold = true })
  vim.api.nvim_set_hl(0, 'StatuslineLiveOff', { fg = c.dark_red, bg = 'NONE', bold = true })

  -- Make the native chrome groups transparent so nothing but our own colours
  -- shows: the heart fill paints the WHOLE row itself (see M.render), so any
  -- leftover 'StatusLine' background would only ever show as a stray seam if
  -- the heart count rounds a column short. WinBar/TabLine are included here
  -- too since baseline.winbar (the top row) relies on the same "our own
  -- colours paint everything" approach. The colorscheme is applied AFTER this
  -- runs and repaints these groups, hence the ColorScheme autocmd in M.setup.
  for _, name in ipairs({
    'WinBar', 'WinBarNC',
    'TabLine', 'TabLineFill', 'TabLineSel',
    'StatusLine', 'StatusLineNC',
  }) do
    local hl = vim.api.nvim_get_hl(0, { name = name, link = false })
    hl.bg = 'NONE'
    vim.api.nvim_set_hl(0, name, hl)
  end
end

local function mode_info()
  local mode = vim.api.nvim_get_mode().mode
  return MODES[mode] or { mode:upper(), 'StatuslineNormal' }
end

function M.render()
  -- Live Claude-edit playback state (baseline.follow), tucked against the
  -- bottom-right corner heart. Toggled by clicking the portrait pane or
  -- :FollowClaude; follow.toggle() calls redrawstatus, since nothing else
  -- repaints the statusline for it.
  local live_on = require('baseline.follow').config.enabled
  local live = ' live: ' .. (live_on and 'on' or 'off') .. ' '
  local live_hl = live_on and 'StatuslineLiveOn' or 'StatuslineLiveOff'
  -- Tile the fill glyph (2 dashes per gap: terminal cells are ~2x taller than
  -- wide, so a single dash reads shorter than the single-row vbar banners.lua
  -- uses vertically) from column 0 -- the bottom-LEFT frame corner heart -- up
  -- to the live block, and ALWAYS end on a heart in the very last column: the
  -- edge frame columns (baseline.banners) run down to the row above this one,
  -- and the corner hearts are what close the frame. The mode block float (see
  -- below) simply overlays this row when the focused window is a bottom pane.
  local g = theme.glyphs
  local tilew = math.max(1, theme.dw(g.fill))
  local avail = math.max(0, vim.o.columns - theme.dw(live) - 1)
  local groups = math.floor(avail / tilew)
  local hearts = string.rep(g.fill, groups) .. string.rep(g.hdash, avail - groups * tilew)
  return '%#StatuslineHeart#' .. hearts .. '%#' .. live_hl .. '#' .. live .. '%#StatuslineHeart#' .. g.heart
end

-- ---------------------------------------------------------------------------
-- Mode block float
-- ---------------------------------------------------------------------------
--
-- One reusable 1-row float at the focused window's bottom-left corner, sitting
-- on the row just below it: the inter-window divider row (blank, fillchars
-- horiz=' ') for stacked panes, or the global statusline row for bottom panes.
-- zindex 37: above panetabs' tab tops (35) and banners' junction floats (36)
-- so the block wins where they cross, below the collapsed-sidebar strip (60)
-- and typical plugin floats (50) -- and below 50 also means baseline.portrait
-- ignores it when deciding whether a float covers the kitty head.

local pool = require('baseline.overlay').new('statusline')
local anchor = nil

-- A window the block can anchor to: a real tiled window, not a float and not
-- one of baseline.banners' 1-column frame edges. When focus is elsewhere (a
-- telescope prompt, say) the block stays on the last real window and just
-- keeps tracking the mode -- INSERT while a plugin prompt is up is correct.
local function anchorable(win)
  return require('baseline.panes').is_content(win)
end

local function update_block()
  local cur = vim.api.nvim_get_current_win()
  if anchorable(cur) then
    anchor = cur
  end
  local win = anchor
  if not (win and vim.api.nvim_win_is_valid(win)) then
    pool:release('mode')
    return
  end

  local info = mode_info()
  local label = ' ' .. info[1] .. ' '
  local width = theme.dw(label)
  -- nvim_win_get_height excludes the winbar row while nvim_win_get_position
  -- points AT it (same convention baseline.banners works off), so top + height
  -- (+ winbar) is the first row below the window. Clamp to the statusline row
  -- so a bottom pane can't push the block onto the cmdline.
  local pos = vim.api.nvim_win_get_position(win)
  local has_winbar = vim.api.nvim_get_option_value('winbar', { win = win }) ~= ''
  local row = math.min(
    pos[1] + vim.api.nvim_win_get_height(win) + (has_winbar and 1 or 0),
    vim.o.lines - vim.o.cmdheight - 1
  )
  local col = math.min(pos[2], math.max(0, vim.o.columns - width))

  pool:claim('mode', {
    row = row,
    col = col,
    width = width,
    height = 1,
    zindex = theme.Z.modeblock,
    lines = { label },
    winhl = 'Normal:' .. info[2],
  })
end

function M.setup()
  vim.o.laststatus = 3 -- one statusline for the whole editor, not per-window
  vim.o.statusline = "%{%v:lua.require('baseline.statusline').render()%}"

  apply_hl()
  -- Theme swap: re-apply the groups and force both the row (glyphs are baked
  -- into the rendered string) and the mode block to repaint.
  theme.on_change('statusline', function()
    apply_hl()
    vim.cmd('redrawstatus!')
    require('baseline.frameclock').request('modeblock')
  end)
  local group = vim.api.nvim_create_augroup('BaselineStatusline', { clear = true })
  vim.api.nvim_create_autocmd('ColorScheme', { group = group, callback = apply_hl })

  -- Registered after banners/panetabs (init.lua setup order == frame clock
  -- paint order), so the block paints over the frame laid on the same tick.
  -- Routing ModeChanged through the clock too keeps the update out of any
  -- restricted autocmd context (the paint runs from a scheduled timer) at the
  -- cost of one imperceptible ~16ms frame of latency.
  local frameclock = require('baseline.frameclock')
  frameclock.register('modeblock', update_block)
  vim.api.nvim_create_autocmd({
    'ModeChanged', 'WinEnter', 'WinClosed', 'WinResized', 'VimResized',
    'TabEnter', 'BufWinEnter',
  }, {
    group = group,
    callback = function()
      frameclock.request('modeblock')
    end,
  })
  frameclock.request('modeblock')
end

return M
