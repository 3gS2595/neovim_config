-- Live theme swap: :BaselineTheme must flush every module's baked-in caches.
local t = dofile('tests/helpers.lua')

vim.defer_fn(function()
  local theme = require('baseline.theme')
  local banners = require('baseline.banners')

  t.check('layout built', require('baseline.layout').splash_win() ~= nil)
  t.check('default banner uses heart', banners.build(9):find('♡', 1, true) ~= nil, banners.build(9))
  t.check('statusline row uses heart', require('baseline.statusline').render():find('♡', 1, true) ~= nil)

  local ok, err = pcall(vim.cmd, 'BaselineTheme heart=★ pink=#89b4fa')
  t.check('BaselineTheme command ran', ok, tostring(err))

  vim.defer_fn(function()
    t.check('theme.glyphs.heart swapped', theme.glyphs.heart == '★')
    t.check('theme.glyphs.fill re-derived', theme.glyphs.fill == '★──', theme.glyphs.fill)
    t.check('theme.palette.pink swapped', theme.palette.pink == '#89b4fa')
    t.check('banner cache flushed (build uses star)', banners.build(9):find('★', 1, true) ~= nil, banners.build(9))
    t.check('statusline re-renders with star', require('baseline.statusline').render():find('★', 1, true) ~= nil)
    local hl = vim.api.nvim_get_hl(0, { name = 'BannerVSep' })
    t.check('BannerVSep recoloured', string.format('#%06x', hl.fg or 0) == '#89b4fa', string.format('#%06x', hl.fg or 0))
    local hl2 = vim.api.nvim_get_hl(0, { name = 'PaneTabFill' })
    t.check('PaneTabFill recoloured', string.format('#%06x', hl2.fg or 0) == '#89b4fa', string.format('#%06x', hl2.fg or 0))
    -- Unknown key warns, doesn't error.
    t.check('unknown key handled gracefully', pcall(vim.cmd, 'BaselineTheme bogus=1'))
    t.finish()
  end, 300)
end, 3000)
