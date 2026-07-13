-- Startup layout, border decorators, and the sidebar<->layout callback wiring.
local t = dofile('tests/helpers.lua')

-- Spy decorator: registered AFTER portrait's (registration order = run order),
-- so it sees the ctx portrait's decorator already mutated.
local spy = { called = false, left_edge_from = nil, has_tree = false }
require('baseline.banners').register_border_decorator('zz-test-spy', function(ctx)
  spy.called = true
  spy.left_edge_from = ctx.left_edge_from
  for _, r in ipairs(ctx.wins) do
    if r.ft == 'NvimTree' then
      spy.has_tree = true
    end
  end
end)

local function win_count()
  local n = 0
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(w).relative == '' then
      n = n + 1
    end
  end
  return n
end

-- Wait for the deferred layout build + async fastfetch fit to settle.
vim.defer_fn(function()
  local splash_win = require('baseline.layout').splash_win()
  t.check('layout built (splash_win set)', splash_win ~= nil and vim.api.nvim_win_is_valid(splash_win))
  t.check('portrait column built (tree_win set)', require('baseline.portrait').tree_win() ~= nil)

  -- Force a banner redraw so the spy runs against the settled layout.
  vim.cmd('doautocmd WinResized')
  vim.defer_fn(function()
    t.check('border decorators ran', spy.called)
    t.check('decorator ctx saw the tree', spy.has_tree)
    -- Portrait sits above the tree, so its decorator must have raised the
    -- left-edge start row above banners' default of 1.
    t.check(
      'portrait decorator raised left_edge_from',
      (spy.left_edge_from or 1) > 1,
      'left_edge_from=' .. tostring(spy.left_edge_from)
    )

    -- Sidebar -> layout wiring: collapse('bottom') resolves the pane through
    -- the injected splash_win hook; if wire() never ran it would silently no-op.
    local before = win_count()
    require('baseline.sidebar').collapse('bottom', 9)
    vim.defer_fn(function()
      local after = win_count()
      t.check(
        'sidebar.collapse(bottom) closed the pane via injected splash_win hook',
        after == before - 1,
        string.format('normal wins %d -> %d', before, after)
      )

      require('baseline.sidebar').collapse('tree', 22)
      vim.defer_fn(function()
        local after2 = win_count()
        t.check(
          'sidebar.collapse(tree) closed portrait+tree via portrait handles',
          after2 == after - 2,
          string.format('normal wins %d -> %d', after, after2)
        )
        t.finish()
      end, 400)
    end, 400)
  end, 200)
end, 3000)
