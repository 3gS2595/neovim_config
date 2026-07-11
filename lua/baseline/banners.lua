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
local M = {}

M.config = {
  heart = '♡',
  -- Columns kept free for the winbar's own sections when filling the banner.
  reserve = 30,
  -- Draw an outer heart frame on the window-facing pane edges (left column,
  -- right column, bottom row) so every edge pane closes into a rectangle. The
  -- top is left to the tab/banner row, which already caps the top panes.
  border = true,
  -- Foreground colour for everything.
  fg = '#ff5f87',
}

-- Horizontal banner: ' ♡ ' tiled to fit `width` display columns. Memoized --
-- winbar expressions are re-evaluated constantly and the same few pane widths
-- recur (config.heart is fixed for the session, so the cache never staled).
local build_cache = {}
function M.build(width)
  local line = build_cache[width]
  if not line then
    -- Two '─' per gap, not one: terminal cells are roughly twice as tall as
    -- wide, so a single-column dash reads shorter than the single-row '│'
    -- used in the vertical separators (heart_lines below) unless doubled.
    line = width >= 4 and string.rep(M.config.heart .. '──', math.floor(width / 3)) or ''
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
-- in the shared frame clock (baseline.frameclock). `pool` holds the overlay
-- floats, reused across redraws: `used` counts how many the current redraw has
-- claimed, and anything beyond it is closed afterwards.
local overlay = { enabled = true, pool = {}, used = 0, busy = false }

-- Heart fill for a float: hearts alternating with '│' down a 1-column
-- float, or with '──' across a '♡──' tiled row (the horizontal window-edge /
-- tree-cap rows). Two dashes per gap, not one -- terminal cells are roughly
-- twice as tall as wide, so a single-column dash reads shorter than the
-- single-row '│' used vertically unless doubled.
local function heart_lines(width, height)
  if width == 1 then
    local lines = {}
    for i = 1, height do
      lines[i] = (i % 2 == 1) and M.config.heart or '│'
    end
    return lines
  end
  local line = string.rep(M.config.heart .. '──', math.floor(width / 3))
  local rem = width % 3
  if rem == 1 then
    line = line .. M.config.heart
  elseif rem == 2 then
    line = line .. M.config.heart .. '─'
  end
  return { line }
end

-- Claim the next pooled float and shape it to the given rectangle, creating
-- one only when the pool runs dry. On the common no-op relayout every float
-- matches its previous signature and nothing is touched at all; a moved
-- separator is repositioned in place instead of destroyed and recreated.
-- zindex: 30 keeps separators below typical plugin floats (telescope/noice) so
-- those cover us; junction floats pass 36 (just above the pane-tab overlay at
-- 35) so their heart wins at the crossing column. Both stay below plugins.
local function draw(row, col, width, height, zindex)
  if width < 1 or height < 1 then
    return
  end
  local sig = row .. ':' .. col .. ':' .. width .. ':' .. height .. ':' .. zindex
  local n = overlay.used + 1
  local slot = overlay.pool[n]
  if slot and not api.nvim_win_is_valid(slot.win) then
    slot = nil
  end
  if slot then
    overlay.used = n
    if slot.sig == sig then
      return
    end
    if slot.dims ~= width .. 'x' .. height then
      api.nvim_buf_set_lines(slot.buf, 0, -1, false, heart_lines(width, height))
    end
    api.nvim_win_set_config(slot.win, {
      relative = 'editor',
      row = row,
      col = col,
      width = width,
      height = height,
      zindex = zindex,
    })
    slot.sig, slot.dims = sig, width .. 'x' .. height
    return
  end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  api.nvim_buf_set_lines(buf, 0, -1, false, heart_lines(width, height))
  local ok, win = pcall(api.nvim_open_win, buf, false, {
    relative = 'editor',
    row = row,
    col = col,
    width = width,
    height = height,
    focusable = false,
    zindex = zindex,
    style = 'minimal',
    noautocmd = true, -- creating the float must not retrigger our own redraw
  })
  if ok then
    vim.wo[win].winhighlight = 'Normal:BannerVSep,NormalNC:BannerVSep'
    overlay.used = n
    overlay.pool[n] = { win = win, buf = buf, sig = sig, dims = width .. 'x' .. height }
  end
end

-- Close every pooled float the current redraw did not claim.
local function trim_pool()
  for i = overlay.used + 1, #overlay.pool do
    local slot = overlay.pool[i]
    if slot and api.nvim_win_is_valid(slot.win) then
      pcall(api.nvim_win_close, slot.win, true)
    end
    overlay.pool[i] = nil
  end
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

-- Blank the left edge's hearts ABOVE editor row `from` (0-based). The portrait
-- squares at the top of the tree column keep a clean top and left edge -- the
-- frame "begins" at the tree box's top corner (the seam row, where the tree's
-- heart cap meets it) and runs down from there. Buffer line i renders at
-- editor row i: the edge window sits at row 1, just below the tabline.
local function paint_left_edge(from)
  local win = edge.left
  if not (win and api.nvim_win_is_valid(win)) then
    return
  end
  if edge.left_from == from then
    return
  end
  local buf = api.nvim_win_get_buf(win)
  local lines = {}
  for i = 1, 500 do
    lines[i] = i < from and '' or ((i - from) % 2 == 0 and M.config.heart or '│')
  end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  -- Full column (no tree to stop at): the winbar row is the top corner heart,
  -- like the right edge. Otherwise blank -- the portrait sits above the seam.
  vim.wo[win].winbar = from <= 1 and '%#BannerVSep#' .. M.config.heart or ' '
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
    hearts[i] = (i % 2 == 1) and M.config.heart or '│'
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
  wo.winbar = side == 'right' and '%#BannerVSep#' .. M.config.heart or ' '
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
-- Redraw
-- ---------------------------------------------------------------------------

local function redraw()
  overlay.busy = true
  overlay.used = 0
  if overlay.enabled then
    -- pcall: creating a split fires WinNew synchronously, and a third-party
    -- handler that errors must not leave overlay.busy stuck.
    pcall(ensure_edges)

    -- Snapshot every non-floating, non-edge window ONCE; every pass below
    -- (separators, portrait skip-rows, tree box) works off this table instead
    -- of re-walking the window list and re-querying the API.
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
        -- (e.g. the full-width bottom terminal under the tree|code split), the
        -- vertical line otherwise dies a row short of that pane's horizontal
        -- heart divider -- across the inter-window divider row (which carries
        -- that pane's ╭──╮ tab-tops overlay) and onto its winbar, where a
        -- 2-row tab puts the heart FILL. Extend the separator down onto that
        -- heart row so the two meet on the same line, and lift it above the
        -- pane-tab overlay so the heart shows at the crossing.
        local zindex = 30
        local below = pane_below(bottom, col)
        if below then
          bottom = math.min(below.top, last)
          zindex = 36
        end
        draw(r.top, col, 1, bottom - r.top + 1, zindex)
      end
    end

    -- Outer window-edge frame: the left/right heart columns are the REAL edge
    -- windows (see ensure_edges above), so they never cover pane content the
    -- way the old col-0 / last-col floats did. The bottom row is the
    -- heart-filled status line; the top is the tab rows. Only the file-tree
    -- box seams still need floats here.
    if M.config.border then
      -- The leftmost CONTENT column (the tree/portrait column): just inside
      -- the left edge window and its blank gap column.
      local content_left = (edge.left and api.nvim_win_is_valid(edge.left)) and 2 or 0

      -- Portrait rows in the left column: a float on top of a kitty graphics
      -- placement makes some terminals (notably WezTerm over SSH) drop the
      -- image entirely -- the tree-box seam row below must never land on one.
      local function in_portrait(row)
        for _, r in ipairs(wins) do
          if r.left == content_left and r.ft == 'portrait' and row >= r.top and row <= r.top + r.height - 1 then
            return true
          end
        end
        return false
      end

      -- File-tree box. The tree sits directly below the portrait in the left
      -- column, and directly above the bottom terminal that spans the whole left
      -- area -- the separator loop's own line for the tree (extended down via
      -- pane_below) already meets that terminal, so there is deliberately no
      -- bottom heart row: the tree runs straight into the terminal. Only the
      -- TOP seam (between the portrait and the tree) is left open by the
      -- per-window loop -- add a heart row there so the box closes at the top.
      --
      -- Draw on the blank inter-window divider row just above the tree (top-1)
      -- when one exists, so we cover the gap rather than eat a tree line. If the
      -- portrait abuts the tree with no divider, fall back onto the tree's own top
      -- row -- never onto a portrait row, where a float would drop the kitty head.
      -- Span just the tree's own columns: the vertical connector below owns the
      -- separator column at its right edge, so the heart row must STOP one short
      -- of it -- the row tiles "♡ " and its blank cell would otherwise land on the
      -- separator column and overwrite the connector's heart at the corner.
      --
      -- The left edge's hearts start at the tree box's top corner (seam row),
      -- so the portrait squares above it get no left border. Falls back to the
      -- full column (row 1) when there is no tree to anchor to.
      local ledge_from = 1
      for _, r in ipairs(wins) do
        if r.left == content_left and r.ft == 'NvimTree' then
          local top_row = in_portrait(r.top - 1) and r.top or r.top - 1
          if top_row >= 0 then
            -- Start at column 0 so the row runs from the edge window's own
            -- heart, across the blank gap column, along the tree's top -- one
            -- unbroken cap whose left end IS the frame corner.
            draw(top_row, 0, content_left + r.width, 1, 36)
            ledge_from = math.max(1, top_row)
            -- Close the tree box's top-right corner. The tree|code separator is
            -- otherwise drawn only from the tree's own top row down, so the
            -- divider row between portrait and tree is left uncovered and the
            -- heart row above would hit a void at the corner. Draw a vertical
            -- at the tree's right-edge column spanning just that seam gap (a
            -- no-op when the portrait abuts the tree with no gap row).
            draw(top_row, r.left + r.width, 1, r.top - top_row, 36)
          end
          break
        end
      end
      paint_left_edge(ledge_from)
    end
  else
    destroy_edges()
  end
  trim_pool()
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
  vim.opt.fillchars:append({ vert = on and ' ' or M.config.heart })
  schedule_redraw()
end

function M.toggle_overlay()
  M.enable_overlay(not overlay.enabled)
end

-- ---------------------------------------------------------------------------

local function apply_hl()
  api.nvim_set_hl(0, 'WinSeparator', { fg = M.config.fg, bg = 'NONE', bold = true })
  api.nvim_set_hl(0, 'BannerVSep', { fg = M.config.fg, bg = 'NONE', bold = true })
end

function M.setup()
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
