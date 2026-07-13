-- The shared kitty-graphics core: terminal detection, a persistent
-- non-blocking escape writer, chunked PNG transmit, and the place/remove
-- display escapes. Extracted from baseline.portrait (which keeps the head
-- engine: poses, easing, geometry) so baseline.splash_images can stop
-- mirroring this code -- and so both get the same plumbing: the coalescing
-- writer, probe detection, and float-occlusion helpers.
--
-- We speak the kitty graphics protocol directly, reusing image.nvim's escape
-- helpers (and its SSH tty patch). Transmits ship the raw PNG (f=100) once;
-- the terminal crops + scales at DISPLAY time, so transmits are
-- size-independent and the interactive path is display-only.

local api = vim.api
local uv = vim.uv or vim.loop
local M = {}

-- ---------------------------------------------------------------------------
-- Loading / detection
-- ---------------------------------------------------------------------------

local kitty = nil -- { ok, helpers, codes, utils, tty, ssh } -- loaded once, lazily

local function load()
  -- Only SUCCESS is cached: a failed load retries on the next call, so a
  -- transient race with image.nvim's lazy-loading (seen when detect runs
  -- right at VimEnter) doesn't disable graphics for the whole session.
  if kitty and kitty.ok then
    return true
  end
  kitty = { ok = false }
  pcall(require, 'image') -- trigger image.nvim's lazy-load so its SSH get_tty patch installs
  local ok1, helpers = pcall(require, 'image/backends/kitty/helpers')
  local ok2, codes = pcall(require, 'image/backends/kitty/codes')
  if not (ok1 and ok2) then
    return false
  end
  local oku, utils = pcall(require, 'image/utils')
  kitty.helpers = helpers
  kitty.codes = codes
  kitty.utils = oku and utils or nil -- kept for the tmux pane offset in place()
  kitty.tty = (oku and utils.term and utils.term.get_tty) and utils.term.get_tty() or nil
  kitty.ssh = (vim.env.SSH_CLIENT ~= nil) or (vim.env.SSH_TTY ~= nil)
  kitty.ok = true
  return true
end

-- image.nvim's kitty helpers are present (does NOT prove the terminal speaks
-- the protocol -- see env_supported/detect for that).
function M.supported()
  return load()
end

-- Fast path: terminals that advertise the kitty graphics protocol via env.
-- TERM is forwarded over SSH, so kitty/Ghostty are caught even remotely;
-- WezTerm often isn't (generic TERM) and relies on the probe below.
function M.env_supported()
  local e = vim.env
  local term = (e.TERM or ''):lower()
  if term:find('kitty') or term:find('ghostty') then
    return true
  end
  local tp = (e.TERM_PROGRAM or ''):lower()
  if tp == 'ghostty' or tp == 'wezterm' then
    return true
  end
  return e.KITTY_WINDOW_ID ~= nil or e.GHOSTTY_RESOURCES_DIR ~= nil or e.WEZTERM_PANE ~= nil
end

-- General path: ask the terminal. Send a kitty graphics *query* (a=q); only a
-- kitty-capable terminal answers with an APC '...;OK...' response, which Neovim
-- surfaces via TermResponse. Others ignore the unknown APC, so we time out.
-- Works over SSH (the real terminal is queried), never disturbs the display.
local function probe(cb)
  local done = false
  local grp = api.nvim_create_augroup('KittyProbe', { clear = true })
  local function finish(ok)
    if done then
      return
    end
    done = true
    pcall(api.nvim_del_augroup_by_id, grp)
    cb(ok)
  end
  api.nvim_create_autocmd('TermResponse', {
    group = grp,
    callback = function(ev)
      local seq = (type(ev.data) == 'table' and ev.data.sequence)
        or (type(ev.data) == 'string' and ev.data)
        or vim.v.termresponse
        or ''
      if type(seq) == 'string' and seq:find('\27_G', 1, true) and seq:find('OK', 1, true) then
        finish(true)
      end
    end,
  })
  pcall(function()
    io.stdout:write('\27_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\27\\')
    io.stdout:flush()
  end)
  vim.defer_fn(function()
    finish(false)
  end, 250)
end

-- Resolve whether this terminal can show kitty graphics: env fast-path, else
-- probe. Async: cb(ok).
function M.detect(cb)
  if not load() then
    cb(false)
    return
  end
  if M.env_supported() then
    cb(true)
    return
  end
  probe(cb)
end

-- Read a PNG's pixel dimensions straight from its IHDR (bytes 17-24,
-- big-endian), so callers can derive crop geometry without spawning magick.
function M.png_size(path)
  local fd = io.open(path, 'rb')
  if not fd then
    return nil
  end
  local hdr = fd:read(24)
  fd:close()
  if not hdr or #hdr < 24 then
    return nil
  end
  local function be(s)
    local n = 0
    for i = 1, #s do
      n = n * 256 + s:byte(i)
    end
    return n
  end
  return be(hdr:sub(17, 20)), be(hdr:sub(21, 24))
end

-- ---------------------------------------------------------------------------
-- Non-blocking escape writer
-- ---------------------------------------------------------------------------
--
-- Every DISPLAY escape goes through one persistent, NON-BLOCKING writer.
-- image.nvim's helpers.write is wrong for the interactive path on two counts:
-- over SSH it re-opens and closes the tty file around EVERY escape (three
-- syscalls of pure overhead per frame), and the write itself BLOCKS -- during
-- a resize the pty is already saturated by Neovim's own full-screen redraws,
-- so each repaint stalled the main loop until the link drained. So: open the
-- terminal once, wrap it in a libuv handle, and keep AT MOST ONE escape in
-- flight per key. A new frame for a key that already has one queued just
-- replaces it (latest wins), and the next write starts when the previous one
-- completes -- the paint rate self-clocks to whatever the terminal actually
-- drains, and congestion drops intermediate frames instead of blocking.

local out = {
  handle = nil, -- uv tty handle; false = unavailable (fall back to helpers.write)
  busy = false, -- a write is in flight
  pending = {}, -- key -> latest escape, coalesced while busy
}

local function writer_open()
  -- Over SSH prefer the tty image.nvim resolved; /dev/tty covers the local case
  -- without double-wrapping fd 1 (image.nvim already owns a uv handle on it).
  local paths = {}
  if kitty.ssh and kitty.tty then
    paths[#paths + 1] = kitty.tty
  end
  paths[#paths + 1] = '/dev/tty'
  for _, p in ipairs(paths) do
    local fd = uv.fs_open(p, 'w', 438)
    if fd then
      local ok, h = pcall(uv.new_tty, fd, false)
      if ok and h then
        return h
      end
      pcall(uv.fs_close, fd)
    end
  end
  local ok, h = pcall(uv.new_tty, 1, false)
  return (ok and h) and h or false
end

local pump
pump = function()
  if out.busy or not out.handle then
    return
  end
  local key, seq = next(out.pending)
  if not key then
    return
  end
  out.pending[key] = nil
  out.busy = true
  local ok = pcall(out.handle.write, out.handle, seq, function(err)
    out.busy = false
    if err then
      out.handle = false -- writer broke (e.g. EPIPE); fall back from now on
      return
    end
    pump()
  end)
  if not ok then
    out.busy = false
    out.handle = false
  end
end

-- Queue one display escape under `key`, newest-wins. Callers key by placement
-- id so a still-queued stale frame for the same placement is replaced.
local function write_frame(key, seq)
  if out.handle == nil then
    out.handle = writer_open()
  end
  if not out.handle then
    pcall(kitty.helpers.write, seq, kitty.ssh and kitty.tty or nil, true)
    return
  end
  if kitty.utils and kitty.utils.tmux and kitty.utils.tmux.is_tmux then
    seq = kitty.utils.tmux.escape(seq) -- helpers.write would do this; we bypass it
  end
  out.pending[key] = seq
  pump()
end

-- ---------------------------------------------------------------------------
-- Transmit
-- ---------------------------------------------------------------------------

local KITTY_CHUNK = 4096 -- raw base64 bytes per transmit chunk (matches image.nvim)

-- Send a PNG to the terminal under `image_id` and return ok. Size-independent
-- (the terminal scales at display time), so this never repeats on resize.
-- Over SSH (and native Windows) we ship the file bytes (direct); locally we
-- hand over the path (file medium) and the terminal reads it itself.
--
-- We build the chunked transmit by hand instead of calling image.nvim's
-- write_graphics because that helper does uv.sleep(1) BETWEEN every 4 KB chunk,
-- which for a multi-megabyte sheet would freeze the UI for ~a second. The kitty
-- protocol forbids interleaving other graphics commands mid-transmit, so the
-- chunks stay consecutive -- we just drop the artificial per-chunk sleeps.
--
-- NB: do NOT paint anything (splash repaint, redraw, etc.) between the chunks
-- below. The chunks stream to the terminal fd via the libuv tty handle, and a
-- Neovim UI flush writes to that SAME fd through a different, unsynchronised
-- path -- forcing one mid-loop splices Neovim's bytes into the middle of the
-- in-flight PNG, so it fails to decode and the image vanishes (intermittently,
-- since it's timing-dependent). Keep this a pure write.
function M.transmit(image_id, path)
  if not load() then
    return false
  end
  if vim.fn.filereadable(path) == 0 then
    return false
  end
  local c = kitty.codes.control
  -- Native Windows also ships bytes: it's the exact pipeline the SSH sessions
  -- already prove out, whereas the file medium would be the one leg only
  -- Windows exercises (ConPTY + path-shape quirks, for zero upside -- the
  -- transmit happens once).
  local direct = kitty.ssh or vim.fn.has('win32') == 1
  local medium = direct and c.transmit_medium.direct or c.transmit_medium.file
  local payload
  if direct then
    local fd = io.open(path, 'rb')
    if not fd then
      return false
    end
    payload = fd:read('*all')
    fd:close()
  else
    payload = path -- file medium: the terminal opens this path
  end
  -- kitty wants URL-safe base64 (image.nvim maps '-' -> '/' for the same reason).
  payload = vim.base64.encode(payload):gsub('%-', '/')
  -- The blocking, main-loop-owning writes below are deliberate (see NB above:
  -- while this loop holds the main thread Neovim cannot splice its own UI bytes
  -- between chunks). But open the tty ONCE for the whole transmit --
  -- helpers.write re-opens and closes it around every 4 KB chunk, which for a
  -- big sheet over SSH was ~750 open/write/close syscall triples. Coalesced
  -- display frames still queued are dropped first so their bytes can't land
  -- inside the PNG.
  out.pending = {}
  local sink = (kitty.ssh and kitty.tty) and io.open(kitty.tty, 'w') or nil
  if sink then
    sink:setvbuf('full', 65536) -- fewer, bigger writes; close() flushes the tail
  end
  local is_tmux = kitty.utils and kitty.utils.tmux and kitty.utils.tmux.is_tmux
  local first = true
  for i = 1, #payload, KITTY_CHUNK do
    local piece = payload:sub(i, i + KITTY_CHUNK - 1):gsub('%s', '')
    local more = (i + KITTY_CHUNK <= #payload) and 1 or 0
    local control
    if first then
      -- f=100 raw PNG (no magick, ~1/7th the bytes of RGBA); q=2 silences the ack.
      control = string.format(
        'a=%s,i=%d,f=%d,t=%s,q=2,m=%d',
        c.action.transmit,
        image_id,
        c.transmit_format.png,
        medium,
        more
      )
      first = false
    else
      control = 'm=' .. more -- continuation chunks carry only the more-data flag
    end
    local seq = '\27_G' .. control .. ';' .. piece .. '\27\\'
    if sink then
      sink:write(is_tmux and kitty.utils.tmux.escape(seq) or seq)
    else
      pcall(kitty.helpers.write, seq, nil, true) -- local: image.nvim's resident uv stdout
    end
  end
  if sink then
    sink:close()
  end
  return true
end

-- ---------------------------------------------------------------------------
-- Display
-- ---------------------------------------------------------------------------

-- Place a crop of `image_id` into a screen-cell box, replacing any prior
-- placement with `placement_id` in place. src = {x,y,w,h} source pixels (nil =
-- the whole image); dst = {col,row,cols,rows} in 0-based editor cells; zindex
-- follows kitty's convention (negative => below text, >= 0 => above it).
--
-- We build the framed display escape by hand instead of calling image.nvim's
-- write_graphics_at because that helper parks the cursor with CSI s / CSI u
-- (\x1b[s, \x1b[u). Those SCO save/restore sequences don't round-trip on some
-- terminals (notably WezTerm on Windows): the cursor is left sitting over the
-- pane, so the placement re-anchors a row lower on every move and the image
-- WALKS OFF THE BOTTOM. The unambiguous DEC pair ESC 7 / ESC 8 (DECSC/DECRC)
-- restores correctly everywhere. One synchronized (DEC 2026) frame, so the
-- swap is gapless.
function M.place(image_id, placement_id, src, dst, zindex)
  if not load() then
    return
  end
  local c = kitty.codes.control
  -- screen cursor is 1-based; dst rows come from window positions, which are
  -- 0-based screen cells (tabline row included), so +1 converts to screen cells.
  local x, y = dst.col + 1, dst.row + 1
  -- Inside tmux the graphics cursor is pane-relative; shift to absolute screen cells.
  if kitty.utils and kitty.utils.tmux and kitty.utils.tmux.is_tmux then
    local p = kitty.utils.tmux.get_pane_position()
    x, y = x + p.left, y + p.top
  end
  local keys = {
    c.keys.action .. '=' .. c.action.display,
    c.keys.image_id .. '=' .. image_id,
    c.keys.placement_id .. '=' .. placement_id,
  }
  if src then
    keys[#keys + 1] = c.keys.display_x .. '=' .. src.x -- source crop: left edge
    keys[#keys + 1] = c.keys.display_y .. '=' .. src.y -- source crop: top edge
    keys[#keys + 1] = c.keys.display_width .. '=' .. src.w -- source crop width
    keys[#keys + 1] = c.keys.display_height .. '=' .. src.h -- source crop height
  end
  keys[#keys + 1] = c.keys.display_columns .. '=' .. dst.cols -- scale into this cell box
  keys[#keys + 1] = c.keys.display_rows .. '=' .. dst.rows
  keys[#keys + 1] = c.keys.display_zindex .. '=' .. (zindex or 0)
  keys[#keys + 1] = c.keys.display_cursor_policy .. '=' .. c.display_cursor_policy.do_not_move
  keys[#keys + 1] = c.keys.quiet .. '=2'
  local ESC = '\27'
  local seq = ESC .. '[?2026h' .. ESC .. '7' -- sync on, DEC save cursor
    .. ESC .. '[' .. y .. ';' .. x .. 'H' -- park over the box (absolute, 1-based)
    .. ESC .. '_G' .. table.concat(keys, ',') .. ESC .. '\\' -- the display escape
    .. ESC .. '8' .. ESC .. '[?2026l' -- DEC restore cursor, sync off
  write_frame(placement_id, seq) -- non-blocking; a still-queued older frame for this placement is dropped
end

-- Delete a single placement (d=i keeps the image data resident; uppercase
-- would free it), so one placement can be dropped without re-transmitting.
function M.remove(image_id, placement_id)
  if not (kitty and kitty.ok) then
    return
  end
  local seq = '\27_Ga=d,d=i,i=' .. image_id .. ',p=' .. placement_id .. ',q=2\27\\'
  -- Same writer key as place(): the delete REPLACES any still-queued frame for
  -- this placement, so a coalesced stale frame can't repaint a removed image.
  write_frame(placement_id, seq)
end

-- Delete every placement of one image (data stays resident).
function M.delete(image_id)
  if not (kitty and kitty.ok) then
    return
  end
  write_frame('del:' .. image_id, '\27_Ga=d,d=i,i=' .. image_id .. ',q=2\27\\')
end

-- Free ALL kitty image data (drops every placement too). Used on teardown /
-- atlas rebuild -- NOT on resize, since transmits are size-free.
function M.delete_all()
  if not (kitty and kitty.ok) then
    return
  end
  out.pending = {} -- drop coalesced frames: they'd repaint images we just deleted
  pcall(kitty.helpers.write_graphics, {
    action = kitty.codes.control.action.delete,
    display_delete = 'A',
    quiet = 2,
  })
end

-- ---------------------------------------------------------------------------
-- Float occlusion helpers
-- ---------------------------------------------------------------------------
--
-- A Neovim floating window CANNOT cover a kitty image, whatever its zindex:
-- the terminal composites images, and this config strips backgrounds
-- everywhere (transparent.nvim, NormalFloat bg=none), so a float's blank cells
-- are glass in front of an image below text -- it bleeds straight through a
-- Telescope popup. So clipping is done by the CALLER: draw the image as its
-- box MINUS every overlapping float, one cropped placement per visible rect.

-- A float's border row/column lives OUTSIDE its reported position/size; pad so
-- the image doesn't peek out from behind the border glyphs.
local OCC_PAD = 1

-- Screen rects ({row,col,width,height}) of every float at or above zindex
-- `min_z` (default 50, Neovim's float default -- chrome floats below it are
-- decoration hugging the same edges the images sit on and must not clip).
function M.occluders(min_z)
  min_z = min_z or 50
  local rects = {}
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    local cfg = api.nvim_win_get_config(w)
    if cfg.relative ~= '' and not cfg.hide and (cfg.zindex or 50) >= min_z then
      local pos = api.nvim_win_get_position(w)
      rects[#rects + 1] = {
        row = pos[1] - OCC_PAD,
        col = pos[2] - OCC_PAD,
        width = api.nvim_win_get_width(w) + 2 * OCC_PAD,
        height = api.nvim_win_get_height(w) + 2 * OCC_PAD,
      }
    end
  end
  return rects
end

-- Subtract every occluder from box `g`: the visible remainder as a list of
-- disjoint rects (possibly empty). Classic rectangle splitting -- each occluder
-- carves every rect it touches into up to 4 strips (above/below/left/right).
function M.visible_rects(g, occs)
  local rects = { { row = g.row, col = g.col, width = g.width, height = g.height } }
  for _, o in ipairs(occs) do
    local split = {}
    for _, r in ipairs(rects) do
      local top, bot = math.max(o.row, r.row), math.min(o.row + o.height, r.row + r.height)
      local left, right = math.max(o.col, r.col), math.min(o.col + o.width, r.col + r.width)
      if top >= bot or left >= right then
        split[#split + 1] = r -- no overlap: keep whole
      else
        if top > r.row then
          split[#split + 1] = { row = r.row, col = r.col, width = r.width, height = top - r.row }
        end
        if bot < r.row + r.height then
          split[#split + 1] = { row = bot, col = r.col, width = r.width, height = r.row + r.height - bot }
        end
        if left > r.col then
          split[#split + 1] = { row = top, col = r.col, width = left - r.col, height = bot - top }
        end
        if right < r.col + r.width then
          split[#split + 1] = { row = top, col = right, width = r.col + r.width - right, height = bot - top }
        end
      end
    end
    rects = split
  end
  return rects
end

-- A short signature of the current occluder set, for callers that re-clip on
-- window events and want steady-state calls to cost nothing.
function M.occlusion_sig(min_z)
  local parts = {}
  for _, o in ipairs(M.occluders(min_z)) do
    parts[#parts + 1] = o.row .. ':' .. o.col .. ':' .. o.width .. ':' .. o.height
  end
  return table.concat(parts, '|')
end

return M
