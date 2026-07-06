-- A single shared ~60fps coalescing clock for the cheap, in-process overlay
-- redraws: the separator/frame hearts (baseline.banners) and the tab tops
-- (baseline.panetabs). Before this, each module ran its OWN 16ms throttle, so a
-- resize burst -- which fires WinResized/VimResized into all of them on the same
-- tick -- could land two independent redraws per frame from timers sitting on
-- different phases (worst case ~2x the redraw work, unsynchronised). Routing
-- them through ONE timer means at most a single coalesced pass per frame, run in
-- a fixed order, however many modules requested it.
--
-- Portrait is deliberately NOT on this clock. It writes kitty graphics escapes
-- to the pty -- the dominant resize cost -- and runs its own, longer, drag-aware
-- throttle (~30fps mid-drag) so it can back off while these cheap redraws keep
-- 60fps lockstep with the panes.

local M = {}

local FRAME_MS = 16
local timer = vim.uv.new_timer()
local order = {} -- registration order == paint sequence within a frame
local fns = {} -- name -> paint fn
local want = {} -- name -> true: requested for the next frame
local last = 0 -- vim.uv.now() of the last frame that ran
local queued = false -- a frame timer is currently armed

-- Register a paint fn under a stable name. Called once per module at setup.
-- Registration order fixes the within-frame paint order (banners before
-- panetabs, so the frame is laid before the tab tops that sit above the panes).
function M.register(name, fn)
  if not fns[name] then
    order[#order + 1] = name
  end
  fns[name] = fn
end

-- Request that `name`'s paint runs on the next frame. Coalescing: many calls
-- within one frame window collapse to a single paint, and a trailing frame
-- always lands after the newest request, so the overlay settles on the final
-- layout no matter how the burst is spaced.
function M.request(name)
  if not fns[name] then
    return
  end
  want[name] = true
  if queued then
    return
  end
  queued = true
  local wait = math.max(0, FRAME_MS - (vim.uv.now() - last))
  timer:start(
    wait,
    0,
    vim.schedule_wrap(function()
      queued = false
      last = vim.uv.now()
      -- Snapshot and clear BEFORE painting: a paint can fire layout autocmds
      -- that re-request, and those belong to the NEXT frame, not this one.
      local run = want
      want = {}
      for _, n in ipairs(order) do
        if run[n] then
          pcall(fns[n])
        end
      end
    end)
  )
end

return M
