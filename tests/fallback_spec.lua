-- The `nvim <file>` fallback path (run.sh passes a file argument): side-panel
-- tree, no portrait column. The tree-box heart cap decorator lives in
-- portrait.lua but registers unconditionally, so it must still run here.
local t = dofile('tests/helpers.lua')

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

vim.defer_fn(function()
  vim.cmd('doautocmd WinResized')
  vim.defer_fn(function()
    t.check('border decorators ran on fallback path', spy.called)
    t.check('side-panel tree present', spy.has_tree)
    t.check('no portrait column (fallback confirmed)', require('baseline.portrait').tree_win() == nil)
    -- The side-panel tree starts at the top edge, so the left edge keeps
    -- banners' full-column default; the important part is no error above.
    t.note('left_edge_from', tostring(spy.left_edge_from))
    t.finish()
  end, 200)
end, 2000)
