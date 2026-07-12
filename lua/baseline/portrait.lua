-- Tree column = square "portrait" pane (top) / file tree (bottom, grows to
-- fill the rest of the column).
--
--   +-----------+
--   |  PORTRAIT |   <- square pane: a 3D head that looks toward the mouse,
--   |  (square) |      pinned to the TOP of the column
--   +-----------+
--   | file tree |   <- nvim-tree, fills the remaining column height
--   |           |
--   |           |
--   +-----------+
--
-- The head tracks the mouse live: 'mousemoveevent' + a <MouseMove> map feed
-- getmousepos() into a direction relative to the pane's centre, which selects
-- the nearest precomputed viewing angle ("pose") and shows that pose over the
-- pane.
--
-- DESIGN -- one sheet, crop per frame. Poses are precomputed offline into a single
-- sprite SHEET: a yaw_steps x pitch_steps grid of head renders packed into one PNG
-- (portrait/render.lua + build.sh, a CPU rasterizer over an OBJ, montaged into
-- atlas/sheet.png). At runtime we:
--
--   1. TRANSMIT the sheet to the terminal ONCE, at attach (kitty graphics protocol,
--      f=100 raw PNG). It's the only expensive step and it happens before the user
--      interacts, so there is no warm-up, no background pre-fetch, no caching.
--   2. On every mouse move, emit ONE display escape that crops the cell for the
--      chosen pose out of the sheet (source rect x,y,w,h) and scales it into the
--      pane's cell box (c,r). The pane owns a distinct PLACEMENT id over the
--      image id, so re-placing it REPLACES the head in place -- one escape,
--      no transmit, no delete, no flicker.
--
-- Because the sheet is transmitted once and the terminal rescales at display time,
-- every pose is ready from the first frame and a resize is just a re-crop into the
-- new box -- never a re-transmit. That is the whole reason this file is small: there
-- is nothing to warm.
--
-- KITTY-ONLY. This needs a terminal that speaks the kitty graphics protocol
-- (kitty / Ghostty / WezTerm). If none is detected the panes are left blank and
-- the mouse tracking is never wired up, so a plain terminal pays nothing.

local api = vim.api
local M = {}

M.config = {
  -- Atlas grid: how many discrete viewing angles the sheet packs. The grid also
  -- throttles work -- we only repaint when the cursor crosses into a new cell.
  yaw_steps = 15, -- horizontal angles (left..right) -> sheet columns
  pitch_steps = 9, -- vertical angles (up..down) -> sheet rows
  -- Terminal cells are ~twice as tall as wide; enforce_column uses this to size the
  -- portrait windows into true visual squares (rows ~= cols / aspect).
  cell_aspect = 2.0,
  sheet = nil, -- resolved in setup() to <config>/portrait/atlas/sheet.png
  image_id = 1000, -- kitty image id for the sheet (one resident image, shared by both panes)
  -- kitty display z-index: negative => drawn BELOW text. The square pane shows a
  -- blank scratch buffer, so the head shows through; any real text would occlude it.
  zindex = -1,
  -- The easer's tick rate. <MouseMove> only sets a target; this timer walks the head
  -- toward it and renders at most once per tick, always on the latest target -- so it
  -- also bounds the display rate (<MouseMove> fires far faster than a terminal repaints).
  frame_interval = 16, -- ms (~60fps); raise toward 33 if the link is slow
  -- Paint cadence WHILE a resize burst is in flight. During a drag the head is
  -- only being re-cropped into the moving box (tracking is paused), so a slower
  -- rate just trails the box slightly rather than dropping animation frames --
  -- and it halves the pty escapes that dominate resize cost. 33ms = ~30fps.
  resize_interval = 33, -- ms
  -- Easing time-constant: how fast the head chases the cursor. Lower = snappier,
  -- higher = floatier. ~70ms reads as natural head inertia without feeling laggy. The
  -- grid is discrete, so easing makes a fast swing GLIDE through the in-between poses
  -- we already have instead of jumping cells (which read as jitter).
  ease_tau = 70, -- ms
  -- Idle "return to centre": if no <MouseMove> arrives for this long, the heads
  -- ease back to facing forward (the grid centre) instead of staying frozen at the
  -- last cursor pose. Reuses the same easer, so the swing back glides like any other.
  idle_return = 1500, -- ms
  -- Rows the tree pane keeps when the ideal square would crush it: on a wide
  -- column width/2 (per square) can exceed the height available, so we cap the
  -- square and let it be wider-than-tall rather than starve the tree below it.
  min_tree = 6,
}

-- engine state -------------------------------------------------------------
--
-- `state` holds the shared engine bits: the tree window below the square, kitty
-- readiness, the single transmitted sheet and its per-pose cell size, plus the list
-- of panes (just the top square). Everything that differs per head lives on the
-- pane object (see new_pane).

local state = {
  tree = nil, -- the file-tree window below the square
  panes = {}, -- list of pane objects (just the top square), each an independent head
  active = false, -- attached and running
  ready = false, -- a kitty graphics terminal was detected
  transmitted = false, -- the sheet has been sent to the terminal
  cell = nil, -- {w, h} source pixels per pose, read from the sheet's dimensions
  idle_timer = nil, -- one-shot: fires config.idle_return ms after the last mouse move
  -- True while a resize burst is in flight: mouse tracking is paused (easers
  -- stopped, <MouseMove> ignored) and the repaint path just re-crops the pose
  -- the head entered the resize with. Cleared by a trailing timer once the
  -- burst settles, which re-syncs the heads to wherever the cursor is now.
  resizing = false,
  -- Gates the actual paint (not the transmit/sizing) so the heads never appear
  -- mid-startup: kitty images are composited by the TERMINAL, not Neovim, so they
  -- ignore the splash float's stacking order and would bleed through its blank
  -- (transparent) cells if painted while it's still up. baseline.layout closes this
  -- gate with M.hold_reveal() before the splash is shown; the 'SplashClosed' autocmd
  -- below reopens it once the overlay is gone, so every pane appears together.
  reveal = true,
  -- Set by baseline.sidebar while the tree column is collapsed: the head is
  -- removed from the terminal and no pose is painted, so the 1-cell sliver shows
  -- no squished head. Independent of `reveal` (the startup gate), so a collapse
  -- during normal use doesn't tangle with splash reveal state.
  hidden = false,
  -- Signature of the float rects currently clipping the heads (see the float
  -- occlusion block): check_occlusion() re-clips the placements only when this
  -- actually changes, so window-event storms cost nothing while it's stable.
  occ_sig = '',
}

local uv = vim.uv or vim.loop

-- A pane: one square window showing one head, with its own placement id, easer and
-- geometry cache so each head animates and re-crops independently.
local function new_pane(square, placement_id)
  return {
    square = square, -- the window the head is drawn over
    placement_id = placement_id, -- distinct kitty placement over the shared image
    pose = nil, -- {yi, pi} cell currently shown, so we can skip no-op repaints
    target = nil, -- {ty, tp} continuous index the head is easing toward (the cursor)
    cur = nil, -- {cy, cp} continuous index actually displayed (eased; rounds to `pose`)
    sgeo = nil, -- last square geometry {row,col,width,height}, to skip no-op redraws
    ease_timer = nil, -- uv timer driving the ease; runs only while unsettled
    easing = false, -- whether ease_timer is currently started
  }
end

-- A throwaway, unlisted scratch buffer for a structural pane.
local function scratch()
  local b = api.nvim_create_buf(false, true)
  vim.bo[b].bufhidden = 'wipe'
  vim.bo[b].swapfile = false
  return b
end

-- Strip the gutter chrome from a structural pane so it reads as a clean blank
-- area: the line-number '1', sign/fold columns, cursorline and the ~ end-of-buffer
-- markers all go.
local function blank_win(win)
  if not (win and api.nvim_win_is_valid(win)) then
    return
  end
  local o = { number = false, relativenumber = false, signcolumn = 'no', foldcolumn = '0', cursorline = false, list = false }
  for k, v in pairs(o) do
    pcall(api.nvim_set_option_value, k, v, { win = win })
  end
  -- Append eob (hide ~) WITHOUT replacing the window's fillchars: a plain set
  -- would clobber the global horiz=' ' that banners.lua uses to hide horizontal
  -- dividers, leaving a '─' line between the portrait and the empty pane.
  pcall(api.nvim_win_call, win, function()
    vim.opt_local.fillchars:append({ eob = ' ' })
  end)
end

-- geometry -----------------------------------------------------------------

local banners_mod = nil -- lazy-required once; square_geometry runs per mouse move / repaint

local function square_geometry(pane)
  local pos = api.nvim_win_get_position(pane.square) -- {row, col}, 0-based, editor grid
  local g = {
    row = pos[1],
    col = pos[2],
    width = api.nvim_win_get_width(pane.square),
    height = api.nvim_win_get_height(pane.square),
  }
  -- banners.lua's left edge frame is a real 1-column window plus a blank
  -- separator column, so the square WINDOW starts 2 cells in from the screen
  -- edge. Those cells are blank above the tree's top corner -- stretch the
  -- DRAW box over them (only when the square really is the column just inside
  -- the frame) so the head sits snug against the edge instead of floating 2
  -- cells off it. The frame windows themselves are untouched.
  if banners_mod == nil then
    local ok, m = pcall(require, 'baseline.banners')
    banners_mod = ok and m or false
  end
  local oh = (banners_mod and banners_mod.left_overhead) and banners_mod.left_overhead() or 0
  if oh > 0 and g.col == oh then
    g.col = 0
    g.width = g.width + oh
  end
  return g
end

-- mouse -> pose ------------------------------------------------------------

-- Where is the cursor relative to THIS pane's centre, measured against the FULL
-- Neovim window? Returns normalized (nx, ny) in [-1, 1] with +x right and +y down:
-- 0 at the pane centre and ±1 only when the cursor reaches a window EDGE, so the head
-- ramps gradually across the whole window and hits full tilt only near the edges.
--
-- The portraits sit in the LEFT column, so the centre is off-centre in the window --
-- the gap to the right edge is much bigger than to the left. So each direction is
-- normalized by its OWN distance to the edge it's heading toward (right vs left, down
-- vs up); that pins full-left to the window's left edge and full-right to its right
-- edge, instead of the old code that maxed out within a pane-width of the portrait
-- (denominator was the tiny pane, not the window).
local function cursor_offset(pane)
  local mp = vim.fn.getmousepos()
  -- Reuse the square geometry cached by enforce_column (refreshed on every layout
  -- change) rather than re-querying the windowing layer on every mouse-move event;
  -- cache a fresh query back for the same reason.
  local g = pane.sgeo
  if not g then
    g = square_geometry(pane)
    pane.sgeo = g
  end
  local cx = g.col + g.width / 2
  local cy = g.row + g.height / 2
  -- getmousepos is 1-based and screen-relative; window positions are 0-based
  -- screen cells (they include the tabline row), so subtract 1 to match.
  local dx = (mp.screencol - 1) - cx
  local dy = (mp.screenrow - 1) - cy
  -- Distance from the centre to each window edge (vim.o.columns/lines = full editor
  -- size in cells). Guard against a zero gap when the centre sits on an edge, then
  -- normalize by the gap toward whichever edge the cursor is on so ±1 lands there.
  local right = math.max(1, vim.o.columns - cx)
  local left = math.max(1, cx)
  local down = math.max(1, vim.o.lines - cy)
  local up = math.max(1, cy)
  local nx = dx / (dx >= 0 and right or left)
  local ny = dy / (dy >= 0 and down or up)
  return nx, ny
end

-- The CONTINUOUS atlas index toward the cursor (the un-rounded grid position), so the
-- easer can interpolate through cells rather than snap. The head looks toward the
-- cursor: yaw follows it left/right (nx), pitch up/down (ny matches the atlas's pitch
-- direction, so cursor-above -> head looks up). Clamped to the grid.
local function target_for_cursor(pane)
  local nx, ny = cursor_offset(pane)
  local function idx(n, steps)
    n = math.max(-1, math.min(1, n))
    return (n + 1) / 2 * (steps - 1)
  end
  return idx(nx, M.config.yaw_steps), idx(ny, M.config.pitch_steps)
end

-- kitty graphics -----------------------------------------------------------
--
-- We speak the kitty graphics protocol directly, reusing image.nvim's escape
-- helpers (and its SSH tty patch) for the chunked transmit and the display escape.
-- The sheet is transmitted ONCE (f=100, the raw PNG -- no magick) and the terminal
-- crops + scales a cell out of it at DISPLAY time, so transmits are size-independent
-- and the interactive path is display-only: it can never block on a transmit.

local kitty = nil -- { ok, helpers, codes, tty, ssh } -- loaded once, lazily

local function kitty_load()
  if kitty then
    return kitty.ok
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
  kitty.utils = oku and utils or nil -- kept for the tmux pane offset in kitty_show
  kitty.tty = (oku and utils.term and utils.term.get_tty) and utils.term.get_tty() or nil
  kitty.ssh = (vim.env.SSH_CLIENT ~= nil) or (vim.env.SSH_TTY ~= nil)
  kitty.ok = true
  return true
end

-- graphics writer ------------------------------------------------------------
--
-- Every DISPLAY escape goes through one persistent, NON-BLOCKING writer.
-- image.nvim's helpers.write is wrong for the interactive path on two counts:
-- over SSH it re-opens and closes the tty file around EVERY escape (three
-- syscalls of pure overhead per frame), and the write itself BLOCKS -- during a
-- resize the pty is already saturated by Neovim's own full-screen redraws, so
-- each head repaint stalled the main loop until the SSH link drained. That
-- stall, at up to 60 escapes/sec, was why resizing felt dramatically smoother
-- in terminals without kitty graphics (state.ready=false -> zero escapes).
--
-- So: open the terminal once, wrap it in a libuv handle, and keep AT MOST ONE
-- escape in flight per placement. A new frame for a placement that already has
-- one queued just replaces it (latest wins), and the next write starts when the
-- previous one completes -- the paint rate self-clocks to whatever the terminal
-- actually drains, and congestion drops intermediate poses instead of blocking
-- or queueing them.

local out = {
  handle = nil, -- uv tty handle; false = unavailable (fall back to helpers.write)
  busy = false, -- a write is in flight
  pending = {}, -- placement id -> latest escape, coalesced while busy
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

-- Queue one display escape under `key` (the placement id), newest-wins.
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

-- Read a PNG's pixel dimensions straight from its IHDR (bytes 17-24, big-endian),
-- so we can derive the per-pose cell size from the sheet without spawning magick.
local function png_size(path)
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

local KITTY_CHUNK = 4096 -- raw base64 bytes per transmit chunk (matches image.nvim)

-- Send a PNG to the terminal under `image_id` exactly once and return ok. Size-
-- independent (the terminal scales at display time), so this never repeats on resize.
-- Over SSH we ship the file bytes (direct); locally we hand over the path (file).
--
-- We build the chunked transmit by hand instead of calling image.nvim's
-- write_graphics because that helper does uv.sleep(1) BETWEEN every 4 KB chunk,
-- which for a multi-megabyte sheet would freeze the UI for ~a second. The kitty
-- protocol forbids interleaving other graphics commands mid-transmit, so the chunks
-- stay consecutive -- we just drop the artificial per-chunk sleeps.
--
-- NB: do NOT paint anything (splash repaint, redraw, etc.) between the chunks below.
-- The chunks stream to the terminal fd via the kitty libuv tty handle, and a Neovim
-- UI flush writes to that SAME fd through a different, unsynchronised path -- forcing
-- one mid-loop splices Neovim's bytes into the middle of the in-flight PNG, so it
-- fails to decode and the image vanishes (intermittently, since it's timing-
-- dependent). A previous progress hook here did exactly that; keep this a pure write.
local function kitty_transmit(image_id, path)
  if not kitty_load() then
    return false
  end
  if vim.fn.filereadable(path) == 0 then
    return false
  end
  local c = kitty.codes.control
  -- Over SSH the terminal can't read our filesystem, so we ship the PNG bytes
  -- (direct); locally we hand it the path and let it read the file itself.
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
  -- between chunks). But open the tty ONCE for the whole transmit -- helpers.write
  -- re-opens and closes it around every 4 KB chunk, which for this sheet over SSH
  -- was ~750 open/write/close syscall triples. Coalesced display frames still
  -- queued are dropped first so their bytes can't land inside the PNG.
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

-- Transmit the portrait sheet once and record the per-pose cell size from its PNG
-- dimensions (so we can crop a cell without spawning magick). The byte transmit is
-- kitty_transmit; here we just add the sheet-specific bookkeeping.
local function transmit_sheet()
  if state.transmitted then
    return true
  end
  local path = M.config.sheet
  local sw, sh = png_size(path)
  if not sw or not sh then
    return false
  end
  state.cell = { math.floor(sw / M.config.yaw_steps), math.floor(sh / M.config.pitch_steps) }
  if not kitty_transmit(M.config.image_id, path) then
    return false
  end
  state.transmitted = true
  return true
end

-- Place a crop of `image_id` into a screen-cell box, replacing any prior placement
-- with `placement_id` in place. src = {x,y,w,h} source pixels (nil = the whole
-- image); dst = {col,row,cols,rows} in 0-based editor cells; zindex follows kitty's
-- convention (negative => below text, >= 0 => above it).
--
-- We build the framed display escape by hand instead of calling image.nvim's
-- write_graphics_at because that helper parks the cursor with CSI s / CSI u
-- (\x1b[s, \x1b[u). Those SCO save/restore sequences don't round-trip on some
-- terminals (notably WezTerm on Windows): the cursor is left sitting over the pane,
-- so the kitty placement re-anchors a row lower on every move and the head WALKS
-- OFF THE BOTTOM. The unambiguous DEC pair ESC 7 / ESC 8 (DECSC/DECRC) restores
-- correctly everywhere. Still one synchronized (DEC 2026) frame, so the swap is gapless.
function M.kitty_place(image_id, placement_id, src, dst, zindex)
  if not state.ready or not kitty_load() then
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

-- Delete a single placement (d=i keeps the image data resident; uppercase would free
-- it), so one head can be dropped without re-transmitting the sheet.
function M.kitty_remove(image_id, placement_id)
  if not (kitty and kitty.ok) then
    return
  end
  local seq = '\27_Ga=d,d=i,i=' .. image_id .. ',p=' .. placement_id .. ',q=2\27\\'
  -- Same writer key as kitty_place: the delete REPLACES any still-queued frame
  -- for this placement, so a coalesced stale pose can't repaint a removed head.
  write_frame(placement_id, seq)
end

-- The file-tree window sandwiched between the two portrait heads, or nil if the
-- portrait column was never built (e.g. the `nvim <file>` side-panel fallback).
-- baseline.maps uses it as the fallback focus target when directional navigation
-- would otherwise strand the cursor on a portrait pane.
function M.tree_win()
  return (state.tree and api.nvim_win_is_valid(state.tree)) and state.tree or nil
end

-- float occlusion ------------------------------------------------------------
--
-- A Neovim floating window CANNOT cover the head, whatever its zindex: kitty
-- images are composited by the TERMINAL, and this config strips backgrounds
-- everywhere (transparent.nvim, NormalFloat bg=none), so a float's blank cells
-- are glass in front of an image at z -1 -- the head bleeds straight through a
-- Telescope popup. Neither can the protocol's "under non-default backgrounds"
-- deep-z rule help: transparent floats ARE default-background. So the clipping
-- is done HERE: each head is drawn as the pane box MINUS every overlapping
-- float, one cropped placement per visible rect -- floats carve sections out of
-- the portrait exactly the way they cover text windows.

-- A float's border row/column lives OUTSIDE its reported position/size; pad so
-- the head doesn't peek out from behind the border glyphs (their cell
-- backgrounds are transparent here too, only the strokes would cover it).
local OCC_PAD = 1

-- Screen rects ({row,col,width,height}) of every float that should clip the
-- head. Floats BELOW zindex 50 are ignored: this config's own chrome is floats
-- (banners' edge frame at 30/36, panetabs' top row at 35) hugging the very
-- edges the portrait sits on, and counting them would clip the head
-- permanently. banners.lua deliberately keeps chrome below "typical plugin
-- floats" (50 is Neovim's float default, what telescope/noice use), so that
-- boundary already separates decoration from real popups.
local function occluder_rects()
  local rects = {}
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    local cfg = api.nvim_win_get_config(w)
    if cfg.relative ~= '' and not cfg.hide and (cfg.zindex or 50) >= 50 then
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
local function visible_rects(g, occs)
  local rects = { { row = g.row, col = g.col, width = g.width, height = g.height } }
  for _, o in ipairs(occs) do
    local out = {}
    for _, r in ipairs(rects) do
      local top, bot = math.max(o.row, r.row), math.min(o.row + o.height, r.row + r.height)
      local left, right = math.max(o.col, r.col), math.min(o.col + o.width, r.col + r.width)
      if top >= bot or left >= right then
        out[#out + 1] = r -- no overlap: keep whole
      else
        if top > r.row then
          out[#out + 1] = { row = r.row, col = r.col, width = r.width, height = top - r.row }
        end
        if bot < r.row + r.height then
          out[#out + 1] = { row = bot, col = r.col, width = r.width, height = r.row + r.height - bot }
        end
        if left > r.col then
          out[#out + 1] = { row = top, col = r.col, width = left - r.col, height = bot - top }
        end
        if right < r.col + r.width then
          out[#out + 1] = { row = top, col = right, width = r.col + r.width - right, height = bot - top }
        end
      end
    end
    rects = out
  end
  return rects
end

-- Show pose (yi,pi) on `pane`: crop its cell out of the sheet and scale it into
-- the pane's box -- or, when floats overlap the pane, into each visible rect of
-- it (see the float occlusion block above). Slice k re-uses placement id
-- base*SLICE_STRIDE+k over the shared image id, so re-placing REPLACES the same
-- slice in place (pose changes stay flicker-free) and stale slices past the new
-- count are deleted. The head sits BELOW text (zindex -1) and its pane is a
-- blank scratch buffer, so it shows through.
local SLICE_STRIDE = 64 -- max slices per pane; keeps slice ids unique across panes

local function kitty_show(pane, yi, pi)
  local g = pane.sgeo
  if not g then
    g = square_geometry(pane)
    pane.sgeo = g -- cache back; this runs per pose change
  end
  local cw, ch = state.cell[1], state.cell[2]
  local rects = visible_rects(g, occluder_rects())
  local n = 0
  for _, r in ipairs(rects) do
    if n >= SLICE_STRIDE - 1 then
      break -- slice-id space exhausted (never in practice); drop the leftovers
    end
    -- Skip degenerate slices: the column passes through 0 cells wide while the
    -- sidebar animates it, and a 0-cell box would go out as c=0/r=0 -- which the
    -- protocol reads as "unspecified", rendering the crop at NATURAL pixel size
    -- (a giant head flash) instead of not at all.
    if r.width >= 1 and r.height >= 1 then
      n = n + 1
      -- Crop the source proportionally: this slice covers a fraction of the g.width
      -- x g.height cell box, so it shows the same fraction of the pose's cw x ch
      -- source pixels. Shared edges go through the same floor(), so adjacent
      -- slices meet seamlessly in source space.
      local x0 = math.floor((r.col - g.col) / g.width * cw)
      local x1 = math.floor((r.col + r.width - g.col) / g.width * cw)
      local y0 = math.floor((r.row - g.row) / g.height * ch)
      local y1 = math.floor((r.row + r.height - g.row) / g.height * ch)
      M.kitty_place(
        M.config.image_id,
        pane.placement_id * SLICE_STRIDE + n,
        { x = yi * cw + x0, y = pi * ch + y0, w = math.max(1, x1 - x0), h = math.max(1, y1 - y0) },
        { col = r.col, row = r.row, cols = r.width, rows = r.height },
        M.config.zindex
      )
    end
  end
  -- A fully covered pane leaves n = 0: every slice below gets deleted and the
  -- head is simply gone until a float event re-clips it back in.
  for k = n + 1, pane.slices or 0 do
    M.kitty_remove(M.config.image_id, pane.placement_id * SLICE_STRIDE + k)
  end
  pane.slices = n
end

-- Free the sheet from the terminal (d=A frees image DATA, not just placements, so it
-- drops both panes' placements too). Used on teardown / atlas rebuild -- NOT on
-- resize, since transmits are size-free.
local function kitty_clear()
  if kitty and kitty.ok then
    out.pending = {} -- drop coalesced frames: they'd repaint heads we just deleted
    pcall(kitty.helpers.write_graphics, { action = kitty.codes.control.action.delete, display_delete = 'A', quiet = 2 })
  end
  state.transmitted = false
  for _, pane in ipairs(state.panes) do
    pane.pose = nil
  end
end

-- The render seam: ensure the sheet is resident, then show the pose on `pane`.
-- Silently does nothing until a kitty terminal is confirmed (state.ready), or
-- while the reveal gate is held (pane.pose still tracks the target so the pane
-- shows the right pose the instant the gate reopens).
function M.render_pose(pane, yi, pi)
  if not state.ready then
    return
  end
  if not state.transmitted and not transmit_sheet() then
    return -- sheet missing / no kitty -> leave the panes blank
  end
  if not state.reveal or state.hidden then
    return
  end
  kitty_show(pane, yi, pi)
end

-- Hide/show every head, for baseline.sidebar's tree-column collapse. Hiding
-- removes the placements from the terminal (the sheet stays resident, so showing
-- is a cheap re-place); each pane keeps tracking the cursor while hidden, so the
-- heads are at the right pose the instant they reappear. A no-op without kitty.
function M.set_hidden(hidden)
  state.hidden = hidden and true or false
  if not (state.ready and state.transmitted) then
    return
  end
  for _, pane in ipairs(state.panes) do
    if state.hidden then
      -- The head is placed as occlusion SLICES (placement_id * SLICE_STRIDE + k,
      -- see kitty_show), not under the bare placement id -- delete each slice, or
      -- the terminal keeps compositing the head over the collapsed column.
      for k = 1, pane.slices or 0 do
        M.kitty_remove(M.config.image_id, pane.placement_id * SLICE_STRIDE + k)
      end
      pane.slices = 0
    elseif pane.pose then
      -- The geometry may have moved arbitrarily while hidden (the sidebar
      -- collapses/rebuilds the column with the head hidden), so the cached box
      -- is stale -- drop it and paint into wherever the square is NOW.
      pane.sgeo = nil
      M.render_pose(pane, pane.pose[1], pane.pose[2])
    end
  end
end

-- Close the reveal gate: the sheet still transmits and panes still size/track the
-- cursor, but nothing is actually painted until M.reveal_now() (or a 'SplashClosed'
-- event) reopens it. Call before the splash overlay goes up so no head can slip
-- through its blank cells while startup is still juggling windows.
function M.hold_reveal()
  state.reveal = false
end

-- Reopen the reveal gate and paint every pane's current pose at once, so the whole
-- column appears in a single frame instead of trickling in as each head happens to
-- repaint.
function M.reveal_now()
  state.reveal = true
  if not (state.ready and state.transmitted) then
    return -- sheet never landed (no kitty / still in flight) -- nothing to paint yet
  end
  if state.hidden then
    return -- tree column collapsed (its windows are CLOSED): nothing to paint on.
    -- The gate is open, so expanding the column paints as usual.
  end
  for _, pane in ipairs(state.panes) do
    if pane.pose then
      kitty_show(pane, pane.pose[1], pane.pose[2])
    end
  end
end

-- Re-clip the heads after a window event: if the set of occluding float rects
-- changed, repaint every pane -- kitty_show recomputes the visible slices from
-- the live float list on every paint, so a repaint IS the re-clip. Steady-state
-- calls (a float sitting still, or none around) compare a signature string and
-- send no escapes.
function M.check_occlusion()
  if not (state.ready and state.reveal) then
    return
  end
  local parts = {}
  for _, o in ipairs(occluder_rects()) do
    parts[#parts + 1] = o.row .. ':' .. o.col .. ':' .. o.width .. ':' .. o.height
  end
  local sig = table.concat(parts, '|')
  if sig == state.occ_sig then
    return
  end
  state.occ_sig = sig
  for _, pane in ipairs(state.panes) do
    if pane.pose then
      M.render_pose(pane, pane.pose[1], pane.pose[2])
    end
  end
end

-- easing -------------------------------------------------------------------
--
-- The grid is discrete, so a fast cursor sweep would jump several cells between two
-- mouse events and read as jitter. Instead <MouseMove> only sets a continuous TARGET
-- (target_for_cursor); a timer walks the DISPLAYED index toward it a fraction per tick
-- (exponential smoothing, time-constant config.ease_tau), so a big swing GLIDES through
-- the intermediate poses we already have, with natural head inertia. Each pane runs its
-- own timer, renders only when its rounded cell changes, and stops once settled, so an
-- idle head costs nothing.

-- Round a continuous index to its atlas cell, clamped to the grid.
local function cell(x, steps)
  return math.max(0, math.min(steps - 1, math.floor(x + 0.5)))
end

-- Set a {a,b} pair in place, allocating only the first time, so the per-tick and
-- per-mouse-move paths don't churn a fresh table per event for the GC.
local function set2(t, a, b)
  if t then
    t[1], t[2] = a, b
    return t
  end
  return { a, b }
end

local stop_ease -- fwd decl (ease_tick stops the pane's timer once settled)

local function ease_tick(pane)
  if not (state.active and pane.cur and pane.target) then
    stop_ease(pane)
    return
  end
  -- Framerate-independent smoothing: fraction of the remaining gap to close this tick.
  local a = 1 - math.exp(-M.config.frame_interval / M.config.ease_tau)
  local cy = pane.cur[1] + (pane.target[1] - pane.cur[1]) * a
  local cp = pane.cur[2] + (pane.target[2] - pane.cur[2]) * a
  -- Snap + settle within a fraction of a cell, so the timer can idle until the next move.
  local settled = math.abs(pane.target[1] - cy) < 0.02 and math.abs(pane.target[2] - cp) < 0.02
  if settled then
    cy, cp = pane.target[1], pane.target[2]
  end
  pane.cur[1], pane.cur[2] = cy, cp
  local yi, pi = cell(cy, M.config.yaw_steps), cell(cp, M.config.pitch_steps)
  if not pane.pose or pane.pose[1] ~= yi or pane.pose[2] ~= pi then
    pane.pose = set2(pane.pose, yi, pi)
    M.render_pose(pane, yi, pi)
  end
  if settled then
    stop_ease(pane)
  end
end

local function start_ease(pane)
  if not pane.ease_timer then
    pane.ease_timer = uv.new_timer()
  end
  if not pane.easing then
    pane.easing = true
    pane.ease_timer:start(0, M.config.frame_interval, vim.schedule_wrap(function()
      ease_tick(pane)
    end))
  end
end

stop_ease = function(pane)
  if pane.ease_timer and pane.easing then
    pane.ease_timer:stop()
    pane.easing = false
  end
end

-- After config.idle_return ms with no mouse movement, point every head's target at the
-- grid centre (facing forward) and let the easers glide them back -- so an abandoned
-- cursor doesn't leave the heads frozen mid-glance. Reuses the same target/easer path
-- as a real move, so the return swing is eased identically.
local function face_forward()
  if not state.active or state.resizing then
    return -- paused: idle return would restart an easer mid-resize
  end
  local cy = (M.config.yaw_steps - 1) / 2
  local cp = (M.config.pitch_steps - 1) / 2
  for _, pane in ipairs(state.panes) do
    if pane.square and api.nvim_win_is_valid(pane.square) then
      pane.target = set2(pane.target, cy, cp)
      if not pane.cur then
        pane.cur = { cy, cp }
      end
      start_ease(pane)
    end
  end
end

-- (Re)arm the one-shot idle timer: every mouse move pushes the "return to centre" back
-- another full idle_return window, so the heads only face forward once the cursor has
-- genuinely stopped moving for that long.
local function arm_idle()
  if not state.idle_timer then
    state.idle_timer = uv.new_timer()
  end
  state.idle_timer:stop()
  state.idle_timer:start(M.config.idle_return, 0, vim.schedule_wrap(face_forward))
end

-- Live mouse feed -- cheap. For each pane, just point its target at the cursor and let
-- its easer run; the timers bound the render rate, so the event itself needs no throttle.
local function on_mouse()
  if not state.active or state.resizing then
    return -- mid-resize: the head holds its pose; pause_tracking resumes us
  end
  for _, pane in ipairs(state.panes) do
    if pane.square and api.nvim_win_is_valid(pane.square) then
      local ty, tp = target_for_cursor(pane)
      pane.target = set2(pane.target, ty, tp)
      if not pane.cur then
        pane.cur = { ty, tp } -- first ever sample: start at the target, no opening swing
      end
      start_ease(pane)
    end
  end
  arm_idle() -- cursor moved: reset the idle clock so the heads stay tracking
end

-- Show the pane's current pose into its (possibly new) geometry, seeding a centred pose
-- the first time so attach/rebuild paint something before the mouse moves.
local function redraw(pane)
  if not pane.pose then
    local yi = math.floor((M.config.yaw_steps - 1) / 2)
    local pi = math.floor((M.config.pitch_steps - 1) / 2)
    pane.pose = { yi, pi }
    pane.cur = pane.cur or { yi, pi }
    pane.target = pane.target or { yi, pi }
  end
  M.render_pose(pane, pane.pose[1], pane.pose[2])
end

-- square sizing ------------------------------------------------------------

local function hh(win)
  return (win and api.nvim_win_is_valid(win)) and api.nvim_win_get_height(win) or 0
end

-- Re-show a pane's head into its square's CURRENT geometry, whatever size it now is,
-- WITHOUT forcing any heights. This is the only thing that runs on a user drag, so
-- manual resizes are respected rather than fought -- the head just re-crops into
-- the box the user chose. A true no-op when the geometry hasn't actually moved
-- (transmits are size-independent, so a resize is only a re-crop -- redraw() does
-- exactly that), so unrelated layout events cost nothing.
local function refresh_square(pane)
  if not (pane.square and api.nvim_win_is_valid(pane.square)) then
    return
  end
  local g = square_geometry(pane)
  local sg = pane.sgeo
  if sg and sg.row == g.row and sg.col == g.col and sg.width == g.width and sg.height == g.height then
    return
  end
  pane.sgeo = g
  redraw(pane)
end

-- Force the portrait window back to a true visual square (rows ~= cols / aspect) by
-- handing the tree the leftover height. This necessarily OVERRIDES whatever height the
-- square currently has, so it must NOT run on a height-only WinResized (the user
-- dragging the portrait/tree border) -- only on events that reflow the whole layout
-- anyway (terminal resize, window close, tab switch), on the initial attach, and on a
-- WIDTH change (dragging the column's vertical border re-squares the portrait to the
-- new width so it never squishes). It only ever resizes the tree + square panes (never
-- a global `wincmd =`), so other columns keep the size the user gave them.
--
-- The square sits in the SAME column as the tree, sharing its width; the square's
-- natural height is width/aspect. We size it to that target and let the tree below it
-- absorb the remainder.
local function enforce_column()
  if not (state.tree and api.nvim_win_is_valid(state.tree)) then
    return
  end
  local panes = {}
  for _, p in ipairs(state.panes) do
    if p.square and api.nvim_win_is_valid(p.square) then
      panes[#panes + 1] = p
    end
  end
  if #panes == 0 then
    return
  end

  -- All windows in the column share a width; derive the square target from the
  -- DRAWN width (square_geometry stretches the box over the left edge frame's
  -- chrome columns), so the head stays a true visual square once extended.
  local w = square_geometry(panes[1]).width
  local target = math.max(3, math.floor(w / M.config.cell_aspect + 0.5))

  -- Total column height = tree + all squares. Cap each square so the tree keeps its
  -- minimum once every square has been carved out of the column.
  local col_h = hh(state.tree)
  for _, p in ipairs(panes) do
    col_h = col_h + hh(p.square)
  end
  if col_h > 0 then
    local max_total = math.max(0, col_h - M.config.min_tree)
    target = math.max(3, math.min(target, math.floor(max_total / #panes)))
  end

  -- Size each square to `target`; the tree between them absorbs the remainder. We set
  -- heights directly with equalalways off (so the change stays in this column) and the
  -- tree flexible (winfixheight off) so it -- not some other column -- takes the delta.
  -- baseline.layout pins its bottom terminal with winfixheight, so the delta also
  -- can't leak downward out of the top row into that pane.
  if col_h > 0 then
    local ea = vim.o.equalalways
    vim.o.equalalways = false
    vim.wo[state.tree].winfixheight = false
    for _, p in ipairs(panes) do
      if hh(p.square) ~= target then
        vim.wo[p.square].winfixheight = false
        pcall(api.nvim_win_set_height, p.square, target)
        vim.wo[p.square].winfixheight = true
      end
    end
    vim.o.equalalways = ea
  end

  for _, p in ipairs(panes) do
    refresh_square(p)
  end
end

-- kitty-protocol detection --------------------------------------------------

-- Fast path: terminals that advertise the kitty graphics protocol via env. TERM
-- is forwarded over SSH, so kitty/Ghostty are caught even remotely; WezTerm often
-- isn't (generic TERM) and relies on the probe below.
local function env_kitty()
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
-- surfaces via TermResponse. Others ignore the unknown APC, so we time out. This
-- works over SSH (the real terminal is queried) and never disturbs the display.
local function probe_kitty(cb)
  local done = false
  local grp = api.nvim_create_augroup('PortraitKittyProbe', { clear = true })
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

-- Resolve whether this terminal can show the portraits: env fast-path, else probe.
local function detect_kitty(cb)
  if not kitty_load() then
    cb(false)
    return
  end
  if env_kitty() then
    cb(true)
    return
  end
  probe_kitty(cb)
end

-- wiring -------------------------------------------------------------------

local function setup_autocmds()
  local group = api.nvim_create_augroup('Portrait', { clear = true })
  -- Re-square on events that reflow the whole layout anyway. WinResized is handled
  -- separately below: a WIDTH change (vertical border drag) re-squares so the
  -- portrait follows the column width, but a height-only drag is left alone so the
  -- user can still resize that border by hand. WinScrolled is excluded -- it fires
  -- on every scroll and never moves the squares.
  -- Resize handling, in two tiers:
  --
  --  * KEEP THE HEADS PAINTED, cheaply, while a resize is in flight. The sheet
  --    stays resident in the terminal across resizes (transmits are size-free),
  --    so re-showing the CURRENT pose into the CURRENT box is one tiny display
  --    escape per pane -- no re-transmit, no easing, no window sizing.
  --  * RE-SQUARE only once the burst settles. enforce_column forces window
  --    heights, and every forced height fires a WinResized cascade through the
  --    other UI modules -- doing that per drag tick is what made resizing jerky.
  local settle_timer = vim.uv.new_timer()

  -- Leading + trailing throttle: the first event fires immediately (the head
  -- never blinks out), the burst coalesces to one run per `ms`, and one more
  -- run always lands after the last event so the final geometry stays painted.
  local function throttled(ms, fn)
    local timer = vim.uv.new_timer()
    local last, queued = 0, false
    return function()
      if queued then
        return
      end
      queued = true
      -- ms may be a function so the interval can change per-call (the resize
      -- painter runs faster when idle, slower mid-drag).
      local interval = type(ms) == 'function' and ms() or ms
      timer:start(math.max(0, interval - (vim.uv.now() - last)), 0, vim.schedule_wrap(function()
        queued = false
        last = vim.uv.now()
        fn()
      end))
    end
  end

  -- ONE throttled painter serves both resize tiers -- with two independent
  -- throttles (as before) a terminal resize fired the VimResized AND WinResized
  -- pipelines, whose timers could land paints back to back (~120/sec attempted).
  -- 16ms = a ~60fps cap on ATTEMPTS; the writer behind kitty_place self-clocks
  -- to what the terminal drains, so a congested link just coalesces frames.
  --
  -- This painter is now the BORDER-DRAG path only (WinResized): those never drop
  -- the kitty placements, so a moved box is one atomic re-crop (kitty_place wraps
  -- the update in a DEC-2026 synchronised frame). 16ms (~60fps) normally,
  -- config.resize_interval (~30fps) while a drag is in flight -- pause_tracking
  -- sets state.resizing BEFORE repaint() runs, so a drag always takes the slower
  -- path; the 16ms fallback only covers a stray repaint outside a burst.
  --
  -- The OS/terminal resize path (VimResized) does NOT come through here: kitty
  -- drops every placement on a grid resize, and over a saturated pty our repaint
  -- lands too late to cover the gap, so repainting each tick just flickers the
  -- heads in and out. Instead that path HOLDS all paints for the burst (see
  -- `hold` below) and brings the heads back in one clean repaint on settle.
  local hold = false
  local repaint = throttled(function()
    return state.resizing and M.config.resize_interval or 16
  end, function()
    -- A sideways drag changes the column WIDTH: re-square to follow it, so the
    -- portrait shrinks/grows with the tree column instead of squishing (the
    -- height delta goes to the tree below, i.e. the square shrinks upward).
    -- A height-only drag (the portrait/tree border itself) is still respected:
    -- enforce_column only runs when the width actually moved.
    local w_changed = false
    for _, pane in ipairs(state.panes) do
      if pane.square and api.nvim_win_is_valid(pane.square) and pane.sgeo then
        if square_geometry(pane).width ~= pane.sgeo.width then
          w_changed = true
          break
        end
      end
    end
    if w_changed then
      enforce_column() -- resizes each square to the new width and refreshes it
    else
      for _, pane in ipairs(state.panes) do
        refresh_square(pane)
      end
    end
  end)

  -- Pause the mouse tracking for the duration of any resize burst: steering the
  -- head is pointless while the layout is in flux, and a border drag delivers
  -- <MouseMove> alongside every WinResized, so the easers would emit pose-change
  -- frames that compete with the grid repaints for the same link. While paused,
  -- `repaint` above just keeps re-cropping the pose the head ENTERED the resize
  -- with; the trailing timer then resumes tracking from wherever the cursor
  -- actually ended up. 200ms sits past the 150ms enforce_column settle, so the
  -- resume retargets against the final geometry, not a mid-reflow one.
  local resume_timer = vim.uv.new_timer()
  local function pause_tracking()
    if not state.resizing then
      state.resizing = true
      if state.idle_timer then
        state.idle_timer:stop() -- no drifting back to centre mid-resize either
      end
      for _, pane in ipairs(state.panes) do
        stop_ease(pane)
      end
    end
    resume_timer:stop()
    resume_timer:start(200, 0, vim.schedule_wrap(function()
      state.resizing = false
      on_mouse() -- re-sync: point the heads at the cursor's current position
    end))
  end

  api.nvim_create_autocmd({ 'VimResized', 'WinClosed', 'TabEnter' }, {
    group = group,
    callback = function(ev)
      if ev.event == 'VimResized' and state.ready then
        pause_tracking()
        -- Hold: the terminal has already cleared the heads for this tick; don't
        -- repaint into a grid that keeps dropping them. The settle below brings
        -- them back once, cleanly, when the drag stops.
        hold = true
      end
      settle_timer:stop()
      settle_timer:start(150, 0, vim.schedule_wrap(function()
        hold = false
        enforce_column()
        -- The heads were held (and the terminal dropped their placements) through
        -- the burst, so their cached geometry may match the final box -- which
        -- would make enforce_column's refresh_square skip them and leave them
        -- invisible. Drop the cache first so every pane truly repaints once.
        for _, pane in ipairs(state.panes) do
          pane.sgeo = nil
          refresh_square(pane)
        end
      end))
    end,
  })
  -- A user dragging a border (WinResized): height-only drags just re-crop the
  -- heads into their new boxes (manual resizing respected); a width change
  -- re-squares the portrait to the new column width (see `repaint` above).
  -- Gated on state.ready: without kitty graphics there is nothing to paint, so
  -- resizes in a plain terminal skip portrait entirely (enforce_column in the
  -- settle path above still shapes the column).
  api.nvim_create_autocmd('WinResized', {
    group = group,
    callback = function()
      -- `not hold`: during an OS/terminal resize burst, WinResized fires too
      -- (window sizes change with the grid), but the heads are held cleared --
      -- painting here would flicker them back in for one frame before the next
      -- VimResized tick drops them again. A pure border drag sets no hold.
      if state.ready and not hold then
        pause_tracking()
        repaint()
      end
    end,
  })
  -- Re-clip the heads around floats (Telescope, lazy.nvim, ...) as they open,
  -- move and close -- see the float-occlusion block above kitty_show.
  -- Deferred a tick: at WinNew the float hasn't been positioned yet, and at
  -- WinClosed the window is still alive until the event finishes; a scheduled
  -- check sees the settled layout either way. WinEnter/WinResized catch floats
  -- that move or get reconfigured after they open.
  api.nvim_create_autocmd({ 'WinNew', 'WinClosed', 'WinEnter', 'WinResized' }, {
    group = group,
    callback = function()
      vim.schedule(M.check_occlusion)
    end,
  })
  -- nvim-notify is invisible to the events above: it opens its floats with
  -- noautocmd=true, so no WinNew ever announces a toast and the head bleeds
  -- straight through it (transparent floats are glass, see the occlusion
  -- block). The notify BUFFER still fires FileType, but the WINDOW only opens
  -- on the plugin's next animator tick and then slides while the stack
  -- settles, so one deferred check would race it. Instead FileType starts a
  -- short poll: check_occlusion is signature-diffed (steady ticks send no
  -- escapes), and the timer stops once no notify float is left -- the final
  -- tick, plus the WinClosed above, restores the full head.
  local notify_poll = assert(vim.uv.new_timer())
  local function notify_float_alive()
    for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
      local cfg = api.nvim_win_get_config(w)
      if cfg.relative ~= '' and vim.bo[api.nvim_win_get_buf(w)].filetype == 'notify' then
        return true
      end
    end
    return false
  end
  api.nvim_create_autocmd('FileType', {
    group = group,
    pattern = 'notify',
    callback = function()
      local ticks = 0 -- grace before the alive-check: the float opens ~a frame after us
      notify_poll:start(50, 50, vim.schedule_wrap(function()
        ticks = ticks + 1
        M.check_occlusion()
        if ticks > 4 and not notify_float_alive() then
          notify_poll:stop()
        end
      end))
    end,
  })

  -- Reopen the reveal gate once the startup splash overlay is gone, painting every
  -- pane's already-tracked pose in one frame. `once` because a fresh 'Portrait'
  -- group (and gate) is created per attach, so a stale listener can't fire twice.
  api.nvim_create_autocmd('User', {
    group = group,
    pattern = 'SplashClosed',
    once = true,
    callback = function()
      M.reveal_now()
    end,
  })

end

-- Live mouse tracking, wired only once a kitty graphics terminal is CONFIRMED
-- (attach_column's detect callback): without one there is no head to steer, so a
-- plain terminal never pays for mousemoveevent delivery or the easer timers
-- behind it. mousemoveevent makes the UI deliver <MouseMove>; the map is cheap
-- (compute pose, compare, maybe one escape per pane) so firing on every motion
-- is fine. Mapped across modes since the event arrives in whatever mode is active.
local function setup_mouse()
  vim.o.mousemoveevent = true
  -- Plain (non-expr) map: the function runs and the key is consumed, so nothing is
  -- typed. (An <expr> map returning '<Nop>' literally inserted "<Nop>".)
  vim.keymap.set({ 'n', 'i', 'v', 't' }, '<MouseMove>', function()
    on_mouse() -- cheap: just retarget the heads; the easers bound the render rate
  end, { desc = 'Portrait: follow cursor' })

  -- The portrait's click-to-toggle (live Claude-edit playback) lives in
  -- baseline.panetabs' left-button router, NOT here: a second global
  -- <LeftMouse> map would clobber the router (or be clobbered by it,
  -- whichever setup ran last).
end

-- Register a square window as a head, keeping the structural pane clean. Returns the
-- pane object; the engine starts driving it once M.attach_column runs.
local function add_pane(square)
  vim.wo[square].winbar = '' -- keep the portrait pane clean (no heart banner)
  vim.wo[square].winfixheight = true -- 'equalalways' must not resize the square
  -- Distinct placement id per pane over the shared image id, so multiple heads could be
  -- displayed (and replaced) independently without clobbering each other.
  local pane = new_pane(square, M.config.image_id + #state.panes)
  state.panes[#state.panes + 1] = pane
  return pane
end

-- Detect kitty once, then start driving every registered pane: size the column and
-- paint each head's first pose. Detection/transmit are shared, so this runs once for
-- the whole column regardless of how many heads it holds.
local function attach_column()
  api.nvim_set_hl(0, 'Portrait', { bg = 'NONE', fg = require('baseline.banners').config.fg })
  setup_autocmds()
  vim.schedule(function()
    detect_kitty(function(ok)
      state.ready = ok
      state.active = true
      if ok then
        setup_mouse() -- heads exist: start steering them with the cursor
      end
      enforce_column() -- sizes the squares and shows the first pose on each (if ready)
      if not ok then
        vim.notify('[portrait] no kitty graphics protocol detected; panes left blank', vim.log.levels.WARN)
      end
      -- Signal the startup splash that the sprite sheet is resident (or that we
      -- gave up on it), so its loading bar can advance. Fires either way.
      pcall(api.nvim_exec_autocmds, 'User', { pattern = 'PortraitReady', modeline = false })
    end)
  end)
end

-- Build the tree column inside `center` (assumed empty/current): a square portrait
-- pinned to the TOP, the file tree BELOW it, then start the engine. We split the top
-- square off `center` with aboveleft, leaving `center` as the tree window.
function M.setup_center(center)
  -- Top square: split above `center`, focus moves to the new (upper) window. `center`
  -- stays put below it as the tree window.
  api.nvim_set_current_win(center)
  vim.cmd('aboveleft split')
  local top = api.nvim_get_current_win()

  local sbuf = scratch()
  api.nvim_win_set_buf(top, sbuf)
  -- Tag as 'portrait' for baseline.banners (skips this pane when drawing the
  -- left border, since a float over a kitty image drops it) and baseline.maps
  -- (directional nav around the tree column). add_pane() below blanks this
  -- pane's own winbar directly -- otherwise the heart-banner winbar would read
  -- as a separator line above the portrait.
  vim.bo[sbuf].filetype = 'portrait'
  blank_win(top) -- the head is drawn over this pane, so keep it visually empty
  add_pane(top)

  -- Middle window (`center`) gets the file tree.
  api.nvim_set_current_win(center)
  require('nvim-tree.api').tree.open({ current_window = true })

  state.tree = center
  -- nvim-tree pins its window winfixwidth/winfixheight=true (a sidebar default).
  -- Here the tree is a STRUCTURAL pane, so those pins make dragging its border fight
  -- a fixed-size neighbour: Neovim keeps the tree's size and shoves the delta into
  -- other separators (the drag "jumps" and untouched borders move). Release them so
  -- the tree column resizes like any other. (The squares keep winfixheight, set in
  -- add_pane(), so enforce_column owns their heights.)
  pcall(api.nvim_set_option_value, 'winfixwidth', false, { win = center })
  pcall(api.nvim_set_option_value, 'winfixheight', false, { win = center })
  attach_column()
  api.nvim_set_current_win(center)
end

-- The portrait square window (the head pane), or nil. baseline.sidebar closes it
-- when it FULLY collapses the tree column (so the column stops reserving its own
-- separator and merges into the frame's), and hands a fresh container to
-- M.rebuild_column to restore it.
function M.square_win()
  local pane = state.panes[1]
  return (pane and pane.square and api.nvim_win_is_valid(pane.square)) and pane.square or nil
end

-- Rebuild the tree column inside `container` (an empty window that becomes the file
-- tree): re-host the existing head pane on a fresh square split ABOVE it, and reopen
-- nvim-tree BELOW. Used by baseline.sidebar to restore the column it fully CLOSED on
-- collapse. Mirrors setup_center but reuses state.panes[1] instead of add_pane, so the
-- engine (detection, sheet transmit, autocmds, mouse) keeps running untouched.
function M.rebuild_column(container)
  local pane = state.panes[1]
  if not pane then
    return M.setup_center(container) -- nothing to reuse: build fresh
  end
  api.nvim_set_current_win(container)
  vim.cmd('aboveleft split')
  local top = api.nvim_get_current_win()
  local sbuf = scratch()
  api.nvim_win_set_buf(top, sbuf)
  vim.bo[sbuf].filetype = 'portrait'
  blank_win(top)
  vim.wo[top].winbar = ''
  vim.wo[top].winfixheight = true
  -- Re-host the pane on the new square; drop cached geometry/pose so it re-derives.
  pane.square = top
  pane.sgeo, pane.pose, pane.cur, pane.target = nil, nil, nil, nil

  api.nvim_set_current_win(container)
  require('nvim-tree.api').tree.open({ current_window = true })
  state.tree = container
  pcall(api.nvim_set_option_value, 'winfixwidth', false, { win = container })
  pcall(api.nvim_set_option_value, 'winfixheight', false, { win = container })

  -- The head stays HIDDEN through the rebuild: the container is still at the
  -- full width of the vsplit it was carved from, and kitty escapes reach the
  -- terminal immediately (independent of Neovim's redraw), so painting here
  -- would flash a huge head for a frame before baseline.sidebar squeezes the
  -- column to 0 for its ease-open sweep. enforce_column still sizes the panes
  -- and seeds the pose; the caller reveals the head (M.set_hidden(false)) once
  -- the column is at its start-of-animation size, and the sweep's WinResized
  -- repaints grow it with the column.
  enforce_column()
end

-- Drop the sheet from the terminal and reset every pane's geometry, so a rebuilt atlas
-- (e.g. after swapping the model) is picked up on the next show without restarting.
local function reset()
  kitty_clear()
  state.cell = nil
  if state.idle_timer then
    state.idle_timer:stop()
  end
  for _, pane in ipairs(state.panes) do
    stop_ease(pane)
    pane.sgeo = nil
    pane.pose = nil -- force redraw() to reseed and re-show after a rebuild
    pane.cur = nil
    pane.target = nil
  end
end

function M.setup()
  M.config.sheet = M.config.sheet or (vim.fn.stdpath('config') .. '/portrait/atlas/sheet.png')
  api.nvim_create_user_command('Portrait', function(opts)
    if opts.args == 'rebuild' then
      reset()
      for _, pane in ipairs(state.panes) do
        redraw(pane)
      end
    else
      -- Build the panes from the current window, for ad-hoc testing.
      M.setup_center(api.nvim_get_current_win())
    end
  end, {
    nargs = '?',
    complete = function()
      return { 'rebuild' }
    end,
  })
end

return M
