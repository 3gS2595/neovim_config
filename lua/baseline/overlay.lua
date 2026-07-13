-- One pooled, signature-gated float engine for the UI chrome. The heart
-- separators (banners), the ╭──╮ tab tops (panetabs), the collapse handles
-- (sidebar) and the mode block (statusline) are all the same mechanism -- a
-- non-focusable editor-anchored float, reused across redraws and only touched
-- when something about it actually changed -- previously hand-rolled four
-- times. A LEAF module (requires nothing from baseline).
--
-- Each consumer owns a Pool. Within a pool, floats are keyed: pass an explicit
-- key ('tree', a window handle, ...) to address the same float across frames,
-- or nil to auto-key by claim order (positional reuse -- the nth claim gets
-- the nth float, which is how the separator pool repositions moved separators
-- in place). Frame protocol for consumers that redraw everything at once:
--
--   pool:begin()
--   pool:claim(key_or_nil, { row=, col=, width=, height=, zindex=,
--                            lines={...}, marks={{line,c0,c1,group},...},
--                            winhl='Normal:X', sig_extra='' })
--   pool:finish()   -- closes every float not claimed since begin()
--
-- Keyed consumers that manage floats individually skip begin/finish and use
-- claim/release directly. Signatures split in two so the cheap cases stay
-- cheap: geometry changes reposition the window without refilling the buffer
-- (a separator tracking a border drag), and content changes refill without a
-- reposition. `sig_extra` folds external state into the content signature --
-- panetabs uses it to force a repaint on colour-only grab-pulse frames.

local api = vim.api
local M = {}

local ns = api.nvim_create_namespace('baseline_overlay')

local Pool = {}
Pool.__index = Pool

-- A new, empty pool. `name` is only for debugging.
function M.new(name)
  return setmetatable({ name = name, slots = {}, frame = nil, n = 0 }, Pool)
end

local function content_sig(spec)
  local parts = { table.concat(spec.lines, '\1') }
  for _, m in ipairs(spec.marks or {}) do
    parts[#parts + 1] = m[1] .. ',' .. m[2] .. ',' .. m[3] .. ',' .. m[4]
  end
  parts[#parts + 1] = spec.sig_extra or ''
  return table.concat(parts, '\2')
end

local function fill(buf, spec)
  api.nvim_buf_set_lines(buf, 0, -1, false, spec.lines)
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, m in ipairs(spec.marks or {}) do
    pcall(api.nvim_buf_set_extmark, buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
end

-- Start a frame: claims from here on are recorded, and finish() closes
-- whatever this frame didn't claim. Resets the auto-key counter so positional
-- claims line up with the previous frame's.
function Pool:begin()
  self.frame = {}
  self.n = 0
end

-- Ensure a float matching `spec` exists under `key` (nil = auto-key by claim
-- order). No-ops when nothing changed; repositions/refills only the part that
-- did. Returns the float's window (nil if creation failed).
function Pool:claim(key, spec)
  if key == nil then
    self.n = self.n + 1
    key = self.n
  end
  if self.frame then
    self.frame[key] = true
  end
  local slot = self.slots[key]
  if slot and not api.nvim_win_is_valid(slot.win) then
    self.slots[key] = nil
    slot = nil
  end
  local geo = table.concat({ spec.row, spec.col, spec.width, spec.height, spec.zindex or 50 }, ':')
  local content = content_sig(spec)
  local winhl = spec.winhl or ''
  if slot then
    if slot.geo ~= geo then
      pcall(api.nvim_win_set_config, slot.win, {
        relative = 'editor',
        row = spec.row,
        col = spec.col,
        width = spec.width,
        height = spec.height,
        zindex = spec.zindex,
      })
      slot.geo = geo
    end
    if slot.content ~= content then
      fill(slot.buf, spec)
      slot.content = content
    end
    if slot.winhl ~= winhl then
      vim.wo[slot.win].winhighlight = winhl
      slot.winhl = winhl
    end
    return slot.win
  end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  fill(buf, spec)
  local ok, win = pcall(api.nvim_open_win, buf, false, {
    relative = 'editor',
    row = spec.row,
    col = spec.col,
    width = spec.width,
    height = spec.height,
    focusable = false, -- chrome is never a focus target; clicks route elsewhere
    zindex = spec.zindex,
    style = 'minimal',
    noautocmd = true, -- creating chrome must not retrigger the layout redraws driving it
  })
  if not ok then
    return nil
  end
  if winhl ~= '' then
    vim.wo[win].winhighlight = winhl
  end
  self.slots[key] = { win = win, buf = buf, geo = geo, content = content, winhl = winhl }
  return win
end

-- Close one float now.
function Pool:release(key)
  local slot = self.slots[key]
  if slot then
    if api.nvim_win_is_valid(slot.win) then
      pcall(api.nvim_win_close, slot.win, true)
    end
    self.slots[key] = nil
  end
end

-- End the frame: close every float begin()'s frame didn't claim.
function Pool:finish()
  local keep = self.frame or {}
  self.frame = nil
  for key in pairs(self.slots) do
    if not keep[key] then
      self:release(key)
    end
  end
end

-- Close everything (theme swaps: buffers bake glyphs/colours in).
function Pool:reset()
  for key in pairs(self.slots) do
    self:release(key)
  end
end

-- The live window under `key`, or nil.
function Pool:win(key)
  local slot = self.slots[key]
  return (slot and api.nvim_win_is_valid(slot.win)) and slot.win or nil
end

return M
