-- splash_images — draw real images (kitty graphics protocol) OVER the fastfetch
-- splash terminal pane, at cell coordinates the composer exported.
--
-- This is the Neovim runtime half of the flowerfetch composer's "kitty (real
-- image)" layers. The composer writes:
--   ~/.config/fastfetch/kitty/placements.lua   -- where each image goes (cells)
--   ~/.config/fastfetch/kitty/<name>.png        -- the image bytes
-- and this module transmits each PNG to the terminal once and draws it scaled
-- into a cell box over the splash pane, with a z-index. All protocol mechanics
-- (detection, the non-blocking writer, chunked transmit, place/remove, float
-- occlusion) come from baseline.kitty -- the same core baseline.portrait draws
-- the head with, so the two can no longer drift apart.
--
-- Like the head, each image is drawn as its box MINUS every overlapping float
-- at/above theme.Z.plugin (transparent floats are glass in front of kitty
-- images, so a Telescope popup would otherwise show the image through itself),
-- and re-clipped as floats open/move/close.
--
-- SAFE BY CONSTRUCTION: every entry point is wrapped so that a missing placements
-- file, a non-kitty terminal, image.nvim not being present, or no splash pane all
-- result in a silent no-op. It NEVER alters the splash text or the startup path;
-- you invoke it with :SplashImages. Alignment is calibrated live with
-- :SplashImagesNudge and persisted, so you can dial it in without me guessing the
-- pane-tab offset.

local api = vim.api
local kitty = require('baseline.kitty')
local theme = require('baseline.theme')
local M = {}

M.config = {
  dir = vim.fn.expand('~/.config/fastfetch'),
  placements = 'kitty/placements.lua', -- relative to dir
  offset_file = 'kitty/offset.txt',    -- persisted calibration nudge ("row col")
  base_image_id = 2000, -- per-image ids start here (portrait owns 1000)
}

-- file -> { id, w, h }: transmitted once per session; the pixel dims (from the
-- PNG's IHDR) drive the proportional source crops when a float clips the box.
local transmitted = {}

-- Occlusion slices per image: placement ids 1..SLICE_STRIDE-1 over the image's
-- own id (each image has its own id, so no cross-image stride is needed).
local SLICE_STRIDE = 16

-- What's currently on screen: image_id -> { t, box = {row,col,width,height},
-- z, slices }, so float events can re-clip and :SplashImagesClear can remove.
local drawn = {}
local occ_sig = nil

-- Transmit `file` once under `image_id`; returns its {id, w, h} entry or nil.
local function transmit(file, image_id)
  if transmitted[file] then
    return transmitted[file]
  end
  local w, h = kitty.png_size(file)
  if not w or not h then
    return nil
  end
  if not kitty.transmit(image_id, file) then
    return nil
  end
  transmitted[file] = { id = image_id, w = w, h = h }
  return transmitted[file]
end

-- Draw image `t` into cell box `box` (0-based editor cells) at z-index `z`,
-- clipped around occluding floats: one cropped placement per visible rect,
-- source-cropped proportionally so the slices tile the image seamlessly.
-- Deletes stale slices past the new count; returns the count.
local function place_clipped(t, box, z, prev_slices)
  local rects = kitty.visible_rects(box, kitty.occluders(theme.Z.plugin))
  local n = 0
  for _, r in ipairs(rects) do
    if n >= SLICE_STRIDE - 1 then
      break
    end
    if r.width >= 1 and r.height >= 1 then
      n = n + 1
      local x0 = math.floor((r.col - box.col) / box.width * t.w)
      local x1 = math.floor((r.col + r.width - box.col) / box.width * t.w)
      local y0 = math.floor((r.row - box.row) / box.height * t.h)
      local y1 = math.floor((r.row + r.height - box.row) / box.height * t.h)
      kitty.place(
        t.id,
        n,
        { x = x0, y = y0, w = math.max(1, x1 - x0), h = math.max(1, y1 - y0) },
        { col = r.col, row = r.row, cols = r.width, rows = r.height },
        z
      )
    end
  end
  for k = n + 1, prev_slices or 0 do
    kitty.remove(t.id, k)
  end
  return n
end

-- Re-clip every drawn image after a window event, signature-diffed so
-- steady-state calls send no escapes. Wired to float events in M.setup.
local function check_occlusion()
  if not next(drawn) then
    return
  end
  local sig = kitty.occlusion_sig(theme.Z.plugin)
  if sig == occ_sig then
    return
  end
  occ_sig = sig
  for _, d in pairs(drawn) do
    d.slices = place_clipped(d.t, d.box, d.z, d.slices)
  end
end

-- ---- placements + calibration --------------------------------------------
local function path(rel) return M.config.dir .. '/' .. rel end

local function load_placements()
  local p = path(M.config.placements)
  if vim.fn.filereadable(p) == 0 then return nil end
  local ok, data = pcall(dofile, p)
  if not ok or type(data) ~= 'table' then return nil end
  return data
end

local function load_offset()
  local p = path(M.config.offset_file)
  local fd = io.open(p, 'r')
  if not fd then return { row = 0, col = 0 } end
  local s = fd:read('*l') or ''; fd:close()
  local r, c = s:match('^%s*(-?%d+)%s+(-?%d+)')
  return { row = tonumber(r) or 0, col = tonumber(c) or 0 }
end

local function save_offset(off)
  pcall(vim.fn.mkdir, path('kitty'), 'p')
  local fd = io.open(path(M.config.offset_file), 'w')
  if fd then fd:write(off.row .. ' ' .. off.col .. '\n'); fd:close() end
end

-- Find the splash terminal pane. Prefer the handle layout.lua remembers; fall back
-- to scanning for the bottom-left terminal window so the module still works if the
-- layout wasn't built (e.g. you opened a file).
local function splash_win()
  local ok, layout = pcall(require, 'baseline.layout')
  if ok and type(layout.splash_win) == 'function' then
    local w = layout.splash_win()
    if w and api.nvim_win_is_valid(w) then return w end
  end
  -- fallback: the lowest-left terminal window
  local best, best_score
  for _, w in ipairs(api.nvim_list_wins()) do
    local b = api.nvim_win_get_buf(w)
    if vim.bo[b].buftype == 'terminal' then
      local pos = api.nvim_win_get_position(w)
      local score = pos[1] * 1000 - pos[2] -- lower-most, then left-most
      if not best_score or score > best_score then best, best_score = w, score end
    end
  end
  return best
end

-- ---- public --------------------------------------------------------------
function M.available()
  return kitty.supported() and kitty.env_supported()
end

-- Draw all placements over the splash pane. Returns count drawn, or nil + reason.
function M.render(opts)
  opts = opts or {}
  if not kitty.supported() then return nil, 'image.nvim/kitty helpers not found' end
  if not (kitty.env_supported() or opts.force) then return nil, 'no kitty-graphics terminal detected (use :SplashImages! to force)' end
  local data = load_placements()
  if not data then return nil, 'no placements file at ' .. path(M.config.placements) end
  local win = splash_win()
  if not (win and api.nvim_win_is_valid(win)) then return nil, 'splash terminal pane not found' end
  local pos = api.nvim_win_get_position(win) -- {row,col} 0-based
  local off = load_offset()
  -- file-level base_offset (from the placements file) + persisted calibration nudge
  local base = data.base_offset or {}
  local brow = (base.row or 0) + off.row
  local bcol = (base.col or 0) + off.col
  local n = 0
  occ_sig = nil -- force the next occlusion check to re-derive
  for idx, im in ipairs(data.images or {}) do
    local file = im.file
    if file and not file:match('^/') then file = path(file) end
    local t = file and transmit(file, M.config.base_image_id + idx)
    if t then
      -- window top-left is (pos) in 0-based editor cells (positions include
      -- the tabline row); baseline.kitty's place() does the 1-based/tmux shift.
      local box = {
        row = pos[1] + brow + (im.row or 0),
        col = pos[2] + bcol + (im.col or 0),
        width = im.cols or 10,
        height = im.rows or 6,
      }
      local z = im.z or 1
      drawn[t.id] = {
        t = t,
        box = box,
        z = z,
        slices = place_clipped(t, box, z, drawn[t.id] and drawn[t.id].slices),
      }
      n = n + 1
    end
  end
  return n
end

function M.clear()
  for id, d in pairs(drawn) do
    for k = 1, d.slices or 0 do
      kitty.remove(id, k)
    end
  end
  drawn = {}
  occ_sig = nil
end

-- Nudge the calibration offset by (dcol, drow) cells, persist, and redraw.
function M.nudge(dcol, drow)
  local off = load_offset()
  off.col = off.col + (dcol or 0)
  off.row = off.row + (drow or 0)
  save_offset(off)
  M.clear()
  local n, err = M.render()
  if err then vim.notify('[splash_images] ' .. err, vim.log.levels.WARN)
  else vim.notify(string.format('[splash_images] offset = (col %d, row %d), %d image(s)', off.col, off.row, n or 0)) end
end

function M.setup()
  api.nvim_create_user_command('SplashImages', function(a)
    local n, err = M.render({ force = a.bang })
    if err then vim.notify('[splash_images] ' .. err, vim.log.levels.WARN)
    else vim.notify('[splash_images] drew ' .. (n or 0) .. ' image(s)') end
  end, { bang = true, desc = 'Draw composer kitty images over the splash pane' })

  api.nvim_create_user_command('SplashImagesClear', function() M.clear() end,
    { desc = 'Remove the splash kitty images' })

  api.nvim_create_user_command('SplashImagesNudge', function(a)
    local dx, dy = a.fargs[1], a.fargs[2]
    M.nudge(tonumber(dx) or 0, tonumber(dy) or 0)
  end, { nargs = '*', desc = 'Nudge splash-image alignment: :SplashImagesNudge <dcol> <drow>' })

  -- Re-clip around floats as they open, move and close (same event set the
  -- portrait uses; deferred a tick so the float has its final position).
  -- Free when nothing is drawn: check_occlusion bails on an empty registry.
  local group = api.nvim_create_augroup('SplashImagesOcclusion', { clear = true })
  api.nvim_create_autocmd({ 'WinNew', 'WinClosed', 'WinEnter', 'WinResized' }, {
    group = group,
    callback = function()
      vim.schedule(check_occlusion)
    end,
  })
end

return M
