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
  local layout = require('baseline.layout')
  local splash_win = layout.splash_win()
  t.check('layout built (splash_win set)', splash_win ~= nil)
  -- The bottom terminal starts collapsed: layout keeps its handle, the window is closed.
  t.check('bottom terminal starts collapsed', splash_win ~= nil and not vim.api.nvim_win_is_valid(splash_win))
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

    -- Sidebar -> layout wiring, both directions. Expanding the (startup-
    -- collapsed) bottom pane re-splits it and reports the new window through
    -- the injected set_bottom hook; collapse('bottom') then resolves the pane
    -- through the injected splash_win hook. If wire() never ran, both would
    -- silently no-op.
    local closed = win_count()
    require('baseline.sidebar').toggle('bottom')
    vim.defer_fn(function()
      local before = win_count()
      local reopened = layout.splash_win()
      t.check(
        'sidebar.toggle(bottom) re-split the pane and re-pointed layout via injected set_bottom hook',
        before == closed + 1 and reopened ~= nil and vim.api.nvim_win_is_valid(reopened),
        string.format('normal wins %d -> %d', closed, before)
      )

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
    end, 600)
  end, 200)
end, 3000)
