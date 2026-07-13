-- Heart separators between panes: every divider is one repeated glyph.
--
--   * Horizontal dividers (pane tops) -> ' ♡ ' tiled across the window width,
--     rendered on the native winbar (baseline.winbar calls M.winbar() via
--     baseline.panetabs' own fallback).
--   * Vertical separators (side-by-side panes) -> a column of hearts.
--     'fillchars' only paints one cell, so there is no native way to do this;
--     instead a 1-column floating window is drawn over each separator column
--     and repositioned on every layout change. Toggle with :BannerVSep.
--   * Outer frame -> real 1-column edge windows on the left/right screen
--     edges, plus a heart cap over the file-tree box (see the edge section).

local api = vim.api
local frameclock = require('baseline.frameclock')
local theme = require('baseline.theme')
local M = {}

M.config = {
  -- Columns kept free for the winbar's own sections when filling the banner.
  reserve = 30,
  -- Draw an outer heart frame on the window-facing pane edges (left column,
  -- right column, bottom row) so every edge pane closes into a rectangle. The
  -- top is left to the tab/banner row, which already caps the top panes.
  border = true,
}

-- Horizontal banner: ' ♡ ' tiled to fit `width` display columns. Memoized --
-- winbar expressions are re-evaluated constantly and the same few pane widths
-- recur (the theme hook in setup() flushes the cache when the glyph changes).
local build_cache = {}
function M.build(width)
  local line = build_cache[width]
  if not line then
    local g = theme.glyphs
    -- Two dashes per gap, not one: terminal cells are roughly twice as tall as
    -- wide, so a single-column dash reads shorter than the single-row vbar
    -- used in the vertical separators (heart_lines below) unless doubled.
    line = width >= 4 and string.rep(g.heart .. g.hdash .. g.hdash, math.floor(width / 3)) or ''
    build_cache[width] = line
  end
  return line
end

-- Winbar fallback for untagged panes (baseline.panetabs.winbar): fill `win`
-- (current window if omitted), leaving `reserve` columns for that caller's own
-- leading section (diagnostics/navic).
function M.winbar(win)
  win = win or 0
  local w = api.nvim_win_get_width(win) - M.config.reserve
  return M.build(math.max(0, w))
end

-- ---------------------------------------------------------------------------
-- Overlay floats (vertical separators + horizontal heart rows)
-- ---------------------------------------------------------------------------

-- `busy` guards against the WinClosed events our own teardown fires (and against
-- ensure_edges' WinNew re-entering schedule_redraw). Burst coalescing now lives
-- in the shared frame clock (baseline.frameclock); float pooling/reuse in the
-- shared engine (baseline.overlay) -- each redraw claims its floats
-- positionally between pool:begin()/pool:finish().
local overlay = { enabled = true, busy = false }
local pool = require('baseline.overlay').new('banners')

-- Heart fill for a float: hearts alternating with the vbar down a 1-column
-- float, or with doubled dashes across a tiled row (the horizontal window-edge
-- / tree-cap rows). Two dashes per gap, not one -- terminal cells are roughly
-- twice as tall as wide, so a single-column dash reads shorter than the
-- single-row vbar used vertically unless doubled.
local function heart_lines(width, height)
  local g = theme.glyphs
  if width == 1 then
    local lines = {}
    for i = 1, height do
      lines[i] = (i % 2 == 1) and g.heart or g.vbar
    end
    return lines
  end
  local line = string.rep(g.heart .. g.hdash .. g.hdash, math.floor(width / 3))
  local rem = width % 3
  if rem == 1 then
    line = line .. g.heart
  elseif rem == 2 then
    line = line .. g.heart .. g.hdash
  end
  return { line }
end

-- Claim the next pooled float (positional auto-key: the nth draw per redraw
-- reuses the nth float, so a moved separator is repositioned in place instead
-- of destroyed and recreated). zindex: theme.Z.separator keeps separators
-- below typical plugin floats (telescope/noice) so those cover us; junction
-- floats pass theme.Z.junction (just above the pane-tab overlay) so their
-- heart wins at the crossing column. Both stay below plugins.
local function draw(row, col, width, height, zindex)
  if width < 1 or height < 1 then
    return
  end
  pool:claim(nil, {
    row = row,
    col = col,
    width = width,
    height = height,
    zindex = zindex,
    lines = heart_lines(width, height),
    winhl = 'Normal:BannerVSep,NormalNC:BannerVSep',
  })
end

-- ---------------------------------------------------------------------------
-- Edge windows (the outer left/right frame)
-- ---------------------------------------------------------------------------
--
-- The outer frame used to be two 1-column floats at column 0 and the last
-- column -- but the screen edges have no reserved column (unlike the interior
-- separators, which sit on columns Neovim reserves between windows), so those
-- floats COVERED pane content. Each edge is instead a genuine width-1 window
-- (top-level split, winfixwidth) showing a column of hearts, so pane content
-- truly starts inside the frame. The separator column Neovim adds between an
-- edge window and its neighbour is left blank (fillchars vert=' ', and the
-- vsep loop skips it) -- a deliberate 1-column breathing gap between frame and
-- content. Bonus: a real window sits BESIDE the kitty portrait panes instead
-- of floating OVER them, so the left frame is continuous.
local edge = { left = nil, right = nil }

local function is_edge(win)
  return win == edge.left or win == edge.right
end

local function destroy_edge(side)
  local win = edge[side]
  if win and api.nvim_win_is_valid(win) then
    pcall(api.nvim_win_close, win, true)
  end
  edge[side] = nil
  if side == 'left' then
    edge.left_from = nil
  end
end

-- Blank the left edge's hearts ABOVE editor row `from` (0-based). A border
-- decorator raises `from` when the frame should "begin" further down (the
-- portrait decorator anchors it at the tree box's top corner, so the squares
-- above keep a clean top and left edge). Buffer line i renders at editor
-- row i: the edge window sits at row 1, just below the tabline.
local function paint_left_edge(from)
  local win = edge.left
  if not (win and api.nvim_win_is_valid(win)) then
    return
  end
  if edge.left_from == from then
    return
  end
  local buf = api.nvim_win_get_buf(win)
  local g = theme.glyphs
  local lines = {}
  for i = 1, 500 do
    lines[i] = i < from and '' or ((i - from) % 2 == 0 and g.heart or g.vbar)
  end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  -- Full column (no tree to stop at): the winbar row is the top corner heart,
  -- like the right edge. Otherwise blank -- the portrait sits above the seam.
  vim.wo[win].winbar = from <= 1 and '%#BannerVSep#' .. g.heart or ' '
  edge.left_from = from
end

local function destroy_edges()
  destroy_edge('left')
  destroy_edge('right')
end

local function make_edge(side)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  local hearts = {}
  for i = 1, 500 do -- far more rows than any screen; EOB '~' never shows
    hearts[i] = (i % 2 == 1) and theme.glyphs.heart or theme.glyphs.vbar
  end
  api.nvim_buf_set_lines(buf, 0, -1, false, hearts)
  vim.bo[buf].modifiable = false
  -- Top-level split (win = -1): a full-height column at the frame's far edge.
  -- Not noautocmd: the WinNew/WinResized this fires is what tells panetabs and
  -- the winbar to reposition for the shifted pane columns.
  local ok, win = pcall(api.nvim_open_win, buf, false, {
    split = side, -- 'left' | 'right'
    win = -1,
    width = 1,
  })
  if not ok then
    return nil
  end
  -- baseline.winbar leaves tagged edge windows alone: the winbar values below
  -- are ours, and its per-window expression must never overwrite them.
  pcall(api.nvim_win_set_var, win, 'banner_edge', true)
  local wo = vim.wo[win]
  wo.winfixwidth = true
  -- The winbar row must EXIST here: it aligns the frame's top with the tab
  -- rows' heart-fill line. The global 'winbar' is empty (baseline.winbar
  -- applies its expression window-locally), so an empty local value would drop
  -- the row and shift the hearts up one -- set an explicit 1-cell value. For
  -- the right edge that row IS the frame's top corner heart; the left edge
  -- keeps it blank so the portrait above the tree gets no border
  -- (paint_left_edge swaps the heart in when the column runs full height with
  -- no tree to stop at).
  wo.winbar = side == 'right' and '%#BannerVSep#' .. theme.glyphs.heart or ' '
  wo.winhighlight = 'Normal:BannerVSep,NormalNC:BannerVSep'
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = 'no'
  wo.foldcolumn = '0'
  wo.statuscolumn = ''
  wo.wrap = false
  wo.scrolloff = 0
  wo.sidescrolloff = 0
  wo.cursorline = false
  return win
end

-- Create/repair the edge windows. A plugin split with :topleft/:botright
-- (nvim-tree re-opened by hand, say) can slide inside them -- if an edge is no
-- longer at its extreme column, rebuild it. No-op while the cmdline window is
-- open (splits are forbidden there).
local function ensure_edges()
  if vim.fn.getcmdwintype() ~= '' then
    return
  end
  if not (overlay.enabled and M.config.border) then
    destroy_edges()
    return
  end
  if edge.left and api.nvim_win_is_valid(edge.left) and api.nvim_win_get_position(edge.left)[2] ~= 0 then
    destroy_edge('left')
  end
  if
    edge.right
    and api.nvim_win_is_valid(edge.right)
    and api.nvim_win_get_position(edge.right)[2] ~= vim.o.columns - 1
  then
    destroy_edge('right')
  end
  if not (edge.left and api.nvim_win_is_valid(edge.left)) then
    edge.left = make_edge('left')
    edge.left_from = nil -- force the next paint_left_edge to run in full
  end
  if not (edge.right and api.nvim_win_is_valid(edge.right)) then
    edge.right = make_edge('right')
  end
end

-- Columns the frame takes out of the tiling: 2 heart columns + the 2 blank
-- separator columns beside them. baseline.layout subtracts this when sizing
-- the Claude pane so the left area keeps its fastfetch-fitted width.
function M.edge_overhead()
  if overlay.enabled and M.config.border then
    return 4
  end
  return 0
end

-- Chrome columns LEFT of the first content column: the left heart edge window
-- plus the blank separator (breathing-gap) column beside it. baseline.portrait
-- stretches its kitty draw box over these -- they are blank above the tree's
-- top corner -- so the head sits flush against the screen edge.
function M.left_overhead()
  if overlay.enabled and M.config.border then
    return 2
  end
  return 0
end

-- ---------------------------------------------------------------------------
-- Border decorators
-- ---------------------------------------------------------------------------
--
-- Consumers that need frame pieces beyond the plain separators/edges register
-- a callback here instead of being special-cased in the redraw (baseline.portrait
-- closes the file-tree box and anchors the left edge at its top corner). Each
-- decorator runs once per border redraw with a ctx:
--   wins          : snapshot of every normal window ({top,left,width,height,
--                   has_winbar,ft}, 0-based editor cells)
--   content_left  : the leftmost CONTENT column (just inside the left edge
--                   window and its blank gap column; 0 when the frame is off)
--   draw          : draw(row, col, width, height, zindex) -- a heart-filled
--                   float from the shared overlay pool
--   left_edge_from: editor row the left edge's hearts start at (1 = the full
--                   column); a decorator may RAISE it so the frame "begins"
--                   at its own top corner
local decorators = {}

function M.register_border_decorator(name, fn)
  for _, d in ipairs(decorators) do
    if d.name == name then
      d.fn = fn
      return
    end
  end
  decorators[#decorators + 1] = { name = name, fn = fn }
end

-- ---------------------------------------------------------------------------
-- Redraw
-- ---------------------------------------------------------------------------

local function redraw()
  overlay.busy = true
  pool:begin()
  if overlay.enabled then
    -- pcall: creating a split fires WinNew synchronously, and a third-party
    -- handler that errors must not leave overlay.busy stuck.
    pcall(ensure_edges)

    -- Snapshot every non-floating, non-edge window ONCE; every pass below
    -- (separators, border decorators) works off this table instead of
    -- re-walking the window list and re-querying the API.
    local wins = {}
    for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
      if api.nvim_win_get_config(win).relative == '' and not is_edge(win) then
        local pos = api.nvim_win_get_position(win)
        wins[#wins + 1] = {
          top = pos[1],
          left = pos[2],
          width = api.nvim_win_get_width(win),
          height = api.nvim_win_get_height(win),
          has_winbar = api.nvim_get_option_value('winbar', { win = win }) ~= '',
          ft = vim.bo[api.nvim_win_get_buf(win)].filetype,
        }
      end
    end

    -- The pane that the separator ending at `row`, column `col` runs into below.
    -- Take the NEAREST window beneath whose horizontal span reaches `col` (a same-
    -- column neighbour has `col` as its own right edge; a wider pane contains it).
    -- Only a wider one (col strictly inside) is a horizontal divider crossing our
    -- column -- a same-column neighbour just continues the line via its own
    -- separator, so return nil for it (and for the screen edge).
    local function pane_below(row, col)
      local best
      for _, r in ipairs(wins) do
        if r.top > row and r.left <= col and col <= r.left + r.width then
          if not best or r.top < best.top then
            best = r
          end
        end
      end
      if best and col < best.left + best.width then
        return best
      end
      return nil
    end

    -- The separator columns beside the edge windows stay BLANK (the breathing
    -- gap between frame and content): the edge windows are already excluded
    -- from `wins` (left gap), and any separator whose right-hand neighbour is
    -- the right edge window is skipped (right gap).
    local rgap = edge.right
      and api.nvim_win_is_valid(edge.right)
      and api.nvim_win_get_position(edge.right)[2] - 1
    -- Stop above a global statusline (laststatus=3): nvim_win_get_height
    -- doesn't subtract it, so a bottom-band pane would otherwise spill a
    -- glyph onto the statusline row.
    local last = vim.o.lines - 1 - (vim.o.laststatus == 3 and 1 or 0)
    for _, r in ipairs(wins) do
      local col = r.left + r.width
      -- Only windows with a neighbour to the right have a separator.
      if col < vim.o.columns and col ~= rgap then
        -- r.top is the window's TOP row -- already the winbar row when the
        -- window has a winbar (text sits one below), so the separator starts
        -- right there and covers the winbar row too.
        local height = r.height + (r.has_winbar and 1 or 0)
        local bottom = math.min(r.top + height - 1, last)
        -- (Top-edge panes sit at row 1, below the always-on tabline. Their
        -- winbar is the heart tab-fill row -- baseline.panetabs draws the tab
        -- TITLE row there -- so the separator already begins on the heart line;
        -- the ╭──╮ tab-tops overlay lives above it on the tabline row, which
        -- stays clear of separator glyphs.)
        -- If a wider pane sits below this separator spanning across its column
        -- (e.g. a terminal split spanning under two columns), the
        -- vertical line otherwise dies a row short of that pane's horizontal
        -- heart divider -- across the inter-window divider row (which carries
        -- that pane's ╭──╮ tab-tops overlay) and onto its winbar, where a
        -- 2-row tab puts the heart FILL. Extend the separator down onto that
        -- heart row so the two meet on the same line, and lift it above the
        -- pane-tab overlay so the heart shows at the crossing.
        local zindex = theme.Z.separator
        local below = pane_below(bottom, col)
        if below then
          bottom = math.min(below.top, last)
          zindex = theme.Z.junction
        end
        draw(r.top, col, 1, bottom - r.top + 1, zindex)
      end
    end

    -- Outer window-edge frame: the left/right heart columns are the REAL edge
    -- windows (see ensure_edges above), so they never cover pane content the
    -- way the old col-0 / last-col floats did. The bottom row is the
    -- heart-filled status line; the top is the tab rows. Anything more (the
    -- file-tree box cap) is a registered border decorator, not our knowledge.
    if M.config.border then
      local ctx = {
        wins = wins,
        content_left = (edge.left and api.nvim_win_is_valid(edge.left)) and 2 or 0,
        draw = draw,
        left_edge_from = 1,
      }
      for _, d in ipairs(decorators) do
        pcall(d.fn, ctx)
      end
      paint_left_edge(ctx.left_edge_from)
    end
  else
    destroy_edges()
  end
  pool:finish()
  overlay.busy = false
end

-- Layout events arrive in bursts: a border drag or an OS window resize fires a
-- fresh batch every tick for as long as the drag lasts. The shared frame clock
-- (baseline.frameclock) coalesces them to one redraw per ~60fps frame, in
-- lockstep with panetabs' tab tops on the same clock -- a slower cadence makes
-- the hearts visibly trail the panes, which reads as jerk. The trailing frame
-- always lands after the newest event, so the overlay settles on the final layout.
local function schedule_redraw()
  -- overlay.busy: a redraw is already running (ensure_edges' split fires WinNew
  -- synchronously back into here); the in-flight pass captures the final state,
  -- so there is nothing to queue.
  if overlay.busy then
    return
  end
  frameclock.request('banners')
end

function M.enable_overlay(on)
  overlay.enabled = on
  -- Hide the native vertical line when the overlay owns it; restore a plain
  -- heart on the native separator column when the overlay is off.
  vim.opt.fillchars:append({ vert = on and ' ' or theme.glyphs.heart })
  schedule_redraw()
end

function M.toggle_overlay()
  M.enable_overlay(not overlay.enabled)
end

-- ---------------------------------------------------------------------------

local function apply_hl()
  api.nvim_set_hl(0, 'WinSeparator', { fg = theme.palette.pink, bg = 'NONE', bold = true })
  api.nvim_set_hl(0, 'BannerVSep', { fg = theme.palette.pink, bg = 'NONE', bold = true })
end

function M.setup()
  -- Theme swap: the memoized banner lines, the pooled floats' buffers and the
  -- edge windows all bake the glyph in, so flush/destroy them and rebuild on
  -- the next redraw (enable_overlay also refreshes the fillchars fallback).
  theme.on_change('banners', function()
    build_cache = {}
    pool:reset()
    destroy_edges()
    apply_hl()
    M.enable_overlay(overlay.enabled)
  end)

  -- Blank the native horizontal pieces so the winbar banner is the only
  -- horizontal divider; vert is managed by enable_overlay().
  vim.opt.fillchars:append({
    horiz = ' ',
    horizup = ' ',
    horizdown = ' ',
  })

  apply_hl()
  frameclock.register('banners', redraw)
  local group = api.nvim_create_augroup('BannerSeparators', { clear = true })
  -- The colorscheme is applied after this runs and repaints our groups.
  api.nvim_create_autocmd('ColorScheme', { group = group, callback = apply_hl })

  -- Reposition the vertical overlay whenever the window layout can change.
  api.nvim_create_autocmd(
    { 'WinNew', 'WinClosed', 'WinResized', 'VimResized', 'TabEnter', 'BufWinEnter' },
    { group = group, callback = schedule_redraw }
  )

  -- The edge windows are chrome, not places to land: bounce focus off them
  -- (wincmd hjkl, mouse clicks, wincmd w cycling) back to the last real window,
  -- falling back to any non-edge split if 'previous' is an edge too.
  api.nvim_create_autocmd('WinEnter', {
    group = group,
    callback = function()
      local win = api.nvim_get_current_win()
      if not is_edge(win) then
        return
      end
      vim.schedule(function()
        if api.nvim_get_current_win() ~= win then
          return -- something else already moved focus
        end
        vim.cmd('wincmd p')
        if is_edge(api.nvim_get_current_win()) then
          for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
            if api.nvim_win_get_config(w).relative == '' and not is_edge(w) then
              api.nvim_set_current_win(w)
              break
            end
          end
        end
      end)
    end,
  })

  api.nvim_create_user_command('BannerVSep', function(opts)
    local arg = opts.args
    if arg == 'on' then
      M.enable_overlay(true)
    elseif arg == 'off' then
      M.enable_overlay(false)
    else
      M.toggle_overlay()
    end
  end, {
    nargs = '?',
    complete = function()
      return { 'on', 'off', 'toggle' }
    end,
  })

  M.enable_overlay(overlay.enabled)
end

return M
