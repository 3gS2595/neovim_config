-- The shared kitty graphics core: occlusion math (pure functions), PNG header
-- parsing, signature reactivity, and splash_images' safe no-op paths.
--
-- NOTE: whether the image.nvim helpers actually load is environment-dependent
-- under --headless (image.nvim's tty resolution can fail without a real
-- terminal and poison the module); that state is reported as INFO, not
-- PASS/FAIL. In a real kitty/Ghostty/WezTerm session it loads.
local t = dofile('tests/helpers.lua')

-- PortraitReady fires whether or not kitty was detected; capture it.
local portrait_ready = false
vim.api.nvim_create_autocmd('User', {
  pattern = 'PortraitReady',
  once = true,
  callback = function()
    portrait_ready = true
  end,
})

vim.defer_fn(function()
  local K = require('baseline.kitty')

  t.check('portrait engine attached (PortraitReady fired)', portrait_ready)
  t.note('kitty helpers load (env-dependent headless)', tostring(K.supported()))

  -- png_size straight off the sprite sheet
  local sheet = vim.fn.stdpath('config') .. '/portrait/atlas/sheet.png'
  local w, h = K.png_size(sheet)
  t.check('png_size reads sheet IHDR', w ~= nil and h ~= nil and w > 0 and h > 0, tostring(w) .. 'x' .. tostring(h))

  -- visible_rects: pure-function unit tests
  local box = { row = 10, col = 10, width = 20, height = 10 }
  local full = K.visible_rects(box, {})
  t.check('no occluders -> whole box', #full == 1 and full[1].width == 20 and full[1].height == 10)

  -- occluder covering the middle -> 4 strips whose areas sum to box - occluder
  local mid = K.visible_rects(box, { { row = 12, col = 15, width = 5, height = 3 } })
  local area = 0
  for _, r in ipairs(mid) do
    area = area + r.width * r.height
  end
  t.check('centre occluder -> 4 strips', #mid == 4, tostring(#mid))
  t.check('strip areas sum to box minus occluder', area == 20 * 10 - 5 * 3, tostring(area))

  -- occluder covering everything -> nothing visible
  t.check('full occluder -> no rects', #K.visible_rects(box, { { row = 0, col = 0, width = 100, height = 100 } }) == 0)

  -- occlusion_sig is stable and changes when a plugin-z float opens
  local sig1 = K.occlusion_sig()
  local buf = vim.api.nvim_create_buf(false, true)
  local win = vim.api.nvim_open_win(buf, false, {
    relative = 'editor',
    row = 5,
    col = 5,
    width = 30,
    height = 8,
    zindex = 50,
    style = 'minimal',
  })
  local sig2 = K.occlusion_sig()
  vim.api.nvim_win_close(win, true)
  local sig3 = K.occlusion_sig()
  t.check('occlusion sig reacts to plugin float', sig1 ~= sig2 and sig1 == sig3)

  -- splash_images: render must not error; returns a count or a known reason
  local ok, n, err = pcall(require('baseline.splash_images').render, {})
  t.check('splash_images.render safe', ok, tostring(n) .. ' / ' .. tostring(err))
  t.check(
    'render returned count or reason',
    (type(n) == 'number') or (type(err) == 'string'),
    tostring(n) .. ' / ' .. tostring(err)
  )
  t.check('splash_images.clear safe', (pcall(require('baseline.splash_images').clear)))

  t.finish()
end, 4000)
