-- The collapse handles end to end: the bottom terminal starting collapsed, and
-- the tree -> code column chain that leaves Claude as the only pane (and back).
local t = dofile('tests/helpers.lua')

local api = vim.api
local sidebar = require('baseline.sidebar')
local panes = require('baseline.panes')
local layout = require('baseline.layout')
local G = require('baseline.theme').glyphs

-- Real (tiled, non-frame) windows.
local function content()
  local wins = {}
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if panes.is_content(w) then
      wins[#wins + 1] = w
    end
  end
  return wins
end

-- The handle floats (theme.Z.handle) as { col = screen column, text = glyphs }.
local function handles()
  local out = {}
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    local cfg = api.nvim_win_get_config(w)
    if cfg.relative ~= '' and cfg.zindex == require('baseline.theme').Z.handle then
      local lines = api.nvim_buf_get_lines(api.nvim_win_get_buf(w), 0, -1, false)
      out[#out + 1] = { col = cfg.col, text = table.concat(lines) }
    end
  end
  return out
end

-- Is there a handle showing `glyph`, at screen column `col` when given? (The
-- tree and code handles share their arrows; the column tells them apart.)
local function handle(glyph, col)
  for _, h in ipairs(handles()) do
    if h.text:find(glyph, 1, true) and (col == nil or h.col == col) then
      return true
    end
  end
  return false
end

-- The frame's edge windows must stay 1 column wide through every sweep.
local function edges_intact()
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if panes.is_edge(w) and api.nvim_win_get_width(w) ~= 1 then
      return false
    end
  end
  return true
end

-- Run `steps` in order, `ms` apart (long enough for two 220ms sweeps to settle).
local function sequence(ms, steps)
  local i = 0
  local function nextstep()
    i = i + 1
    if not steps[i] then
      return t.finish()
    end
    local ok, err = pcall(steps[i])
    if not ok then
      t.check('step ' .. i .. ' ran', false, err)
      return t.finish()
    end
    vim.defer_fn(nextstep, ms)
  end
  nextstep()
end

-- Record everything typed at a terminal job. This file is sourced by `-c`,
-- i.e. before VimEnter builds the layout, so the startup sends are caught too.
local typed = {}
local chan_send = api.nvim_chan_send
api.nvim_chan_send = function(chan, data)
  typed[#typed + 1] = tostring(data)
  return chan_send(chan, data)
end
local function was_typed(text)
  for _, s in ipairs(typed) do
    if s:find(text, 1, true) then
      return true
    end
  end
  return false
end

local claude, code_buf, claude_w, view, bottom_buf
-- The separator column just left of the Claude pane: where the code handle sits.
local function sep_col()
  return api.nvim_win_get_position(claude)[2] - 1
end

vim.defer_fn(function()
  sequence(700, {
    function()
      claude = panes.claude_win()
      local code = panes.code_win()
      t.check('layout built (claude + code panes)', claude ~= nil and code ~= nil and claude ~= code)
      local bottom = layout.splash_win()
      t.check('bottom terminal starts collapsed', bottom ~= nil and not api.nvim_win_is_valid(bottom))
      t.check('its expand handle is up', handle(G.bottom_open))
      t.check('code view spans the column height', api.nvim_win_get_height(code) == api.nvim_win_get_height(claude),
        api.nvim_win_get_height(code) .. ' vs ' .. api.nvim_win_get_height(claude))
      t.check('no code handle while the tree is open', not handle(G.code_close, sep_col()), vim.inspect(handles()))
      -- The splash is held back until there is a pane to see it in.
      t.check('splash not rendered into the collapsed pane', not was_typed('fastfetch'), vim.inspect(typed))
      sidebar.toggle('code') -- not on offer yet: must be a no-op
      sidebar.toggle('bottom')
    end,
    function()
      local bottom = layout.splash_win()
      t.check('toggle(bottom) reopens the pane and re-points layout at it', bottom ~= nil and api.nvim_win_is_valid(bottom))
      -- Rendered on first open -- when this machine could measure a splash that
      -- fits (no fastfetch, or a narrow code column, legitimately leaves none).
      t.note('splash rendered on first open', tostring(was_typed('fastfetch')))
      t.check('toggle(code) is a no-op while the tree is open', #content() == 5, tostring(#content()))
      bottom_buf = bottom and api.nvim_win_get_buf(bottom)
      t.check('terminal pane has no line numbers after the re-split', bottom and not vim.wo[bottom].number)
      sidebar.toggle('tree')
    end,
    function()
      t.check('tree column collapsed', require('baseline.portrait').tree_win() == nil and #content() == 3, tostring(#content()))
      t.check('tree expand handle on the frame edge', handle(G.tree_open, 0), vim.inspect(handles()))
      t.check('code handle appears on the separator left of Claude', handle(G.code_close, sep_col()), vim.inspect(handles()))
      -- Park the code view's cursor somewhere recognisable, and focus it.
      local code = panes.code_win()
      code_buf = api.nvim_win_get_buf(code)
      api.nvim_set_current_win(code)
      api.nvim_win_set_cursor(code, { 20, 3 })
    end,
    function()
      view = api.nvim_win_call(panes.code_win(), vim.fn.winsaveview)
      claude_w = api.nvim_win_get_width(claude)
      sidebar.toggle('code')
    end,
    function()
      local wins = content()
      t.check('Claude is the only pane', #wins == 1 and wins[1] == claude, tostring(#wins))
      t.check('it spans the frame', api.nvim_win_get_position(claude)[2] == 2
        and api.nvim_win_get_width(claude) == vim.o.columns - 4, api.nvim_win_get_width(claude))
      t.check('frame edges still 1 column', edges_intact())
      t.check('focus moved to Claude', api.nvim_get_current_win() == claude)
      t.check('code buffer and terminal buffer kept alive', api.nvim_buf_is_valid(code_buf)
        and bottom_buf ~= nil and api.nvim_buf_is_valid(bottom_buf))
      local hs = handles()
      t.check('only the expand handle is left, on the frame edge', #hs == 1 and handle(G.code_open, 0), vim.inspect(hs))
      -- An OS-window resize must leave Claude spanning the screen, and the tree
      -- handle is withheld while the code column is gone.
      vim.cmd('doautocmd VimResized')
      sidebar.toggle('tree')
    end,
    function()
      t.check('resize + toggle(tree) leave Claude alone', #content() == 1
        and api.nvim_win_get_width(claude) == vim.o.columns - 4, api.nvim_win_get_width(claude))
      sidebar.toggle('code')
    end,
    function()
      local code = panes.code_win()
      t.check('code view is back, left of Claude', code ~= nil and code ~= claude
        and api.nvim_win_get_position(code)[2] < api.nvim_win_get_position(claude)[2])
      t.check('Claude pane tag was not copied to it', panes.claude_win() == claude)
      t.check('same buffer', code ~= nil and api.nvim_win_get_buf(code) == code_buf)
      t.check('Claude back at its width', api.nvim_win_get_width(claude) == claude_w,
        api.nvim_win_get_width(claude) .. ' vs ' .. tostring(claude_w))
      t.check('frame edges still 1 column', edges_intact())
      t.check('focus stayed on Claude', api.nvim_get_current_win() == claude)
      if code then
        local v = api.nvim_win_call(code, vim.fn.winsaveview)
        t.check('cursor restored', v.lnum == view.lnum and v.col == view.col, v.lnum .. ':' .. v.col)
        t.check('horizontal scroll restored', v.leftcol == view.leftcol, v.leftcol .. ' vs ' .. view.leftcol)
        t.note('topline', v.topline .. ' (was ' .. view.topline .. ')')
        -- The new window is split off the Claude TERMINAL pane; it must come
        -- back with the file pane's own options, not the terminal's.
        t.check('file-pane options restored (number, scrolloff)', vim.wo[code].number and vim.wo[code].scrolloff == vim.go.scrolloff)
      end
      local bottom = layout.splash_win()
      t.check('terminal came back with the column', bottom ~= nil and api.nvim_win_is_valid(bottom)
        and api.nvim_win_get_buf(bottom) == bottom_buf)
      t.check('handles: tree expand, code collapse, terminal collapse',
        handle(G.tree_open, 0) and handle(G.code_close, sep_col()) and handle(G.bottom_close), vim.inspect(handles()))
      t.check('window minimums still relaxed (tree collapsed)', vim.o.winminwidth == 0)
      sidebar.toggle('tree')
    end,
    function()
      t.check('tree column expands again off the new code view', require('baseline.portrait').tree_win() ~= nil
        and #content() == 5, tostring(#content()))
      t.check('code handle withdrawn with the tree open', not handle(G.code_close, sep_col()), vim.inspect(handles()))
      t.check('window minimums restored', vim.o.winminwidth == 1 and vim.o.winminheight == 1,
        vim.o.winminwidth .. '/' .. vim.o.winminheight)
    end,
  })
end, 3000)
