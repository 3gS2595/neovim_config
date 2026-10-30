-- Claude-style mouse selection for the Claude pane, on the platform where
-- Claude can't do it itself.
--
-- Claude's fullscreen renderer captures the mouse and selects in-app: drag
-- selects, double-click selects a word (a path or URL as one unit),
-- triple-click a line, and the selection is copied to the clipboard on
-- release. On Windows 10 none of that reaches it -- ConPTY swallows the mouse
-- reports (see baseline.scrollguard) -- so a drag over the pane fell through
-- to Neovim's own visual-mode drag instead. That one anchors the selection at
-- the CURSOR, which the click router's startinsert had just parked back on
-- Claude's prompt, so it never started where the drag did; and it still
-- needed a `y`, then an `i` to get back to typing.
--
-- So there the gesture is done here. The press claims the rest of the gesture
-- through baseline.panetabs' click router; the selection is painted over the
-- live terminal by a decoration provider, so Claude's redraws underneath never
-- wipe it and the pane never leaves terminal-mode; and the release copies it
-- to the system clipboard. Everywhere else Claude gets the mouse and does all
-- of this natively, so nothing is registered.
--
-- A selection can't run past the visible rows: Claude's conversation lives on
-- the alternate screen, which has no scrollback in the terminal buffer to
-- select into. Scroll first, then select.
--
-- Ctrl+click is Claude's too, and lost the same way: on a URL it opens the
-- default browser, on a file path Explorer with the file selected. Done here
-- from the visible text, since Neovim keeps no API to the hyperlinks Claude
-- attaches: a URL or path Claude hard-wrapped onto the next row is joined back
-- up first, and a path only opens if it exists (relative ones resolve against
-- Claude's working directory, the one its terminal started in).

local M = {}

local api = vim.api
local scrollguard = require('baseline.scrollguard')

-- How long a copied selection or a Ctrl+clicked link stays lit, as
-- confirmation.
local FLASH_MS = 300

-- Characters a link can run over: everything a URL holds, plus the backslash
-- of a Windows path.
local URL = '[%w%-%._~:/%?#%[%]@!%$&%(%)%*%+,;=%%]'
local LINK = '[%w%-%._~:/%?#%[%]@!%$&%(%)%*%+,;=%%\\]'

-- How near the pane's right edge a row has to end for a link at its end to
-- count as hard-wrapped onto the next row (Claude keeps a small right margin).
local WRAP_SLACK = 3

local ns = api.nvim_create_namespace('termselect')

-- What each press selects, by click count.
local UNITS = {
  ['<LeftMouse>'] = 'char',
  ['<2-LeftMouse>'] = 'word',
  ['<3-LeftMouse>'] = 'line',
  ['<4-LeftMouse>'] = 'line',
}

-- The live selection, or nil: the window/buffer it's in, the unit the press
-- picked, the press cell, the anchor unit's {from, to} range, and the current
-- from/to. Positions are {lnum, vcol}, vcol a 0-based display cell.
local sel = nil

-- `line` split into characters, each with its byte span [b0, b1) and the
-- display cells [c0, c1] it covers. Terminal rows are mostly ASCII (one byte,
-- one cell), so only the rest pays for a width lookup.
local function chars(line)
  local out, b, c = {}, 0, 0
  for ch in line:gmatch('[%z\1-\127\194-\244][\128-\191]*') do
    local w = #ch == 1 and 1 or vim.fn.strdisplaywidth(ch)
    out[#out + 1] = { ch = ch, b0 = b, b1 = b + #ch, c0 = c, c1 = c + w - 1 }
    b, c = b + #ch, c + w
  end
  return out
end

-- Byte range [b0, b1) of `line` covering display cells c0..c1 (inclusive; c1
-- may be math.huge for "to the end"). Terminal rows are stored without their
-- trailing blanks, so cells past the text clamp to #line.
local function span(line, c0, c1)
  local b0, b1
  for _, ch in ipairs(chars(line)) do
    if not b0 and ch.c1 >= c0 then
      b0 = ch.b0
    end
    if ch.c0 <= c1 then
      b1 = ch.b1
    end
  end
  b0 = b0 or #line
  return b0, math.max(b0, b1 or 0)
end

-- Double-click word characters: letters and digits, plus iTerm2's word
-- punctuation (which Claude matches) and URL punctuation, so a path,
-- `file.lua:12` or a whole URL selects as one unit. Beyond ASCII, anything
-- Vim classes as a word character -- which leaves out Claude's UI glyphs (box
-- drawing, the ⏺/⎿ markers) and emoji.
local function is_word(ch)
  if #ch == 1 then
    return ch:find('^[%w/\\%-+~_.:@#?&=%%]$') ~= nil
  end
  local class = vim.fn.charclass(ch)
  return class >= 2 and class ~= 3
end

-- The {from, to} range the unit at `pos` covers: the cell itself, the word
-- around it, or its whole row. A word-click off any word selects just the
-- cell, like a char press.
local function unit_at(buf, unit, pos)
  local lnum, vcol = pos[1], pos[2]
  if unit == 'line' then
    return { lnum, 0 }, { lnum, math.huge }
  end
  if unit == 'word' then
    local cs = chars(api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or '')
    for i, ch in ipairs(cs) do
      if ch.c0 <= vcol and vcol <= ch.c1 then
        if is_word(ch.ch) then
          local a, z = i, i
          while a > 1 and is_word(cs[a - 1].ch) do
            a = a - 1
          end
          while z < #cs and is_word(cs[z + 1].ch) do
            z = z + 1
          end
          return { lnum, cs[a].c0 }, { lnum, cs[z].c1 }
        end
        break
      end
    end
  end
  return pos, pos
end

local function before(p, q)
  return p[1] < q[1] or (p[1] == q[1] and p[2] < q[2])
end

-- The Claude-buffer position under the mouse, clamped into the window's text
-- area so a drag that wanders off the pane keeps selecting up to its edge.
local function cell(win, mp)
  local info = vim.fn.getwininfo(win)[1]
  local lnum = info.topline + mp.screenrow - info.winrow - info.winbar
  local vcol = mp.screencol - info.wincol - info.textoff
  return {
    math.min(math.max(lnum, info.topline), info.botline),
    math.min(math.max(vcol, 0), info.width - info.textoff - 1),
  }
end

-- The display cells the selection covers on row `lnum`.
local function row_cells(s, lnum)
  return lnum == s.from[1] and s.from[2] or 0, lnum == s.to[1] and s.to[2] or math.huge
end

-- What gets copied: each row's selected cells, without the trailing blanks
-- the pane pads rows with.
local function selected_text(s)
  local lines = api.nvim_buf_get_lines(s.buf, s.from[1] - 1, s.to[1], false)
  for i, line in ipairs(lines) do
    local b0, b1 = span(line, row_cells(s, s.from[1] + i - 1))
    lines[i] = line:sub(b0 + 1, b1):gsub('%s+$', '')
  end
  return (table.concat(lines, '\n'):gsub('%s+$', ''))
end

-- Repaint the selection's window. Deferred: this runs from the router's <expr>
-- mappings, where the redraw would be blocked by textlock.
local function redraw(win)
  vim.schedule(function()
    if api.nvim_win_is_valid(win) then
      pcall(api.nvim__redraw, { win = win, valid = false })
    end
  end)
end

local function clear()
  if sel then
    local win = sel.win
    sel = nil
    redraw(win)
  end
end

-- Paint the selection, re-done on every redraw of its window: marks set once
-- would be dropped as the terminal rewrites the rows under them. Rows that
-- continue onto the next one are lit to the window edge, like a terminal's
-- own selection.
local function on_win(_, win, buf, toprow, botrow)
  local s = sel
  if not s or win ~= s.win or buf ~= s.buf then
    return false
  end
  local first = math.max(s.from[1], toprow + 1)
  local last = math.min(s.to[1], botrow + 1)
  if first > last then
    return false
  end
  for i, line in ipairs(api.nvim_buf_get_lines(buf, first - 1, last, false)) do
    local lnum = first + i - 1
    local b0, b1 = span(line, row_cells(s, lnum))
    local final = lnum == s.to[1]
    api.nvim_buf_set_extmark(buf, ns, lnum - 1, b0, {
      end_row = final and lnum - 1 or lnum,
      end_col = final and b1 or 0,
      hl_group = 'Visual',
      hl_eol = not final,
      ephemeral = true,
    })
  end
  return false
end

local function on_drag(mp)
  local s = sel
  if not s or not api.nvim_win_is_valid(s.win) then
    return
  end
  local pos = cell(s.win, mp)
  local from, to = unit_at(s.buf, s.unit, pos)
  s.from = before(from, s.anchor[1]) and from or s.anchor[1]
  s.to = before(s.anchor[2], to) and to or s.anchor[2]
  s.moved = s.moved or pos[1] ~= s.press[1] or pos[2] ~= s.press[2]
  redraw(s.win)
end

-- Copy on release, then let the highlight linger just long enough to see what
-- went. A plain click (press and release on one cell) selects nothing.
local function on_release()
  local s = sel
  if not s then
    return
  end
  if not s.moved then
    clear()
    return
  end
  local text = selected_text(s)
  vim.schedule(function()
    if text ~= '' then
      vim.fn.setreg('+', text)
      vim.notify(('Copied %d characters'):format(vim.fn.strchars(text)))
    end
    vim.defer_fn(function()
      if sel == s then
        clear()
      end
    end, FLASH_MS)
  end)
end

-- Ctrl+click -----------------------------------------------------------------

-- Whether row `a` was hard-wrapped onto row `b`: `a` ends in link characters
-- right at the pane's edge, and `b` picks up with link characters that look
-- like the rest of one -- a separator or digit in them, not just a word (or a
-- list marker), which could as well be the next line of prose.
local function wraps_into(a, b, width)
  if not a or not b then
    return false
  end
  a = a:gsub('%s+$', '')
  if vim.fn.strdisplaywidth(a) < width - WRAP_SLACK or not a:find(LINK .. '$') then
    return false
  end
  local run = b:match('^%s*(' .. LINK .. '+)')
  return run ~= nil
    and #run > 1
    and run:find('[/\\%.%-_=&%?#%%%d]') ~= nil
    and not run:find('^%d+[.)]$')
end

-- The logical line through row `lnum`: it plus the rows it was hard-wrapped
-- across, each continuation's indentation dropped. Returns the joined text and
-- its pieces {lnum, skip, start}: `skip` bytes of indentation dropped from that
-- row, `start` the 0-based offset where it begins in the joined text.
local function logical(buf, lnum, width)
  local rows = api.nvim_buf_get_lines(buf, 0, -1, false)
  local top, bot = lnum, lnum
  while top > 1 and wraps_into(rows[top - 1], rows[top], width) do
    top = top - 1
  end
  while wraps_into(rows[bot], rows[bot + 1], width) do
    bot = bot + 1
  end
  local text, pieces = '', {}
  for l = top, bot do
    local row = rows[l]:gsub('%s+$', '')
    local skip = l == top and 0 or #row:match('^%s*')
    pieces[#pieces + 1] = { lnum = l, skip = skip, start = #text }
    text = text .. row:sub(skip + 1)
  end
  return text, pieces
end

-- Joined-text offset of the cell at `pos`, or nil on a continuation row's
-- dropped indentation.
local function to_offset(buf, pieces, pos)
  for _, p in ipairs(pieces) do
    if p.lnum == pos[1] then
      local b0 = span(api.nvim_buf_get_lines(buf, pos[1] - 1, pos[1], false)[1], pos[2], pos[2])
      return b0 >= p.skip and p.start + b0 - p.skip or nil
    end
  end
end

-- The position of joined-text offset `off`: the cell its character starts at,
-- or with `last`, the cell it ends at.
local function to_pos(buf, pieces, off, last)
  local p = pieces[1]
  for _, q in ipairs(pieces) do
    if q.start <= off then
      p = q
    end
  end
  local line = api.nvim_buf_get_lines(buf, p.lnum - 1, p.lnum, false)[1]
  local b = p.skip + off - p.start
  local w = vim.fn.strdisplaywidth(line:sub(1, last and b + 1 or b))
  return { p.lnum, last and w - 1 or w }
end

-- The http(s) URL in `text` covering offset `off`, and its range [s, e),
-- minus trailing sentence punctuation and any closing bracket it never opened.
local function url_at(text, off)
  local init = 1
  while true do
    local s, e = text:find('https?://' .. URL .. '+', init)
    if not s then
      return nil
    end
    local url = text:sub(s, e)
    while true do
      local last = url:sub(-1)
      local open = ({ [')'] = '%(', [']'] = '%[' })[last]
      if
        last:find("[%.,;:!%?']")
        or (open and select(2, url:gsub(open, '')) < select(2, url:gsub('%' .. last, '')))
      then
        url = url:sub(1, -2)
      else
        break
      end
    end
    if off >= s - 1 and off < s - 1 + #url then
      return url, s - 1, s - 1 + #url
    end
    init = e + 1
  end
end

-- The word around offset `off` in `text` (the double-click word), as a path:
-- an @-mention's @ and a trailing `:line[:col]` or punctuation dropped.
-- Returns it and its range [s, e).
local function path_at(text, off)
  local cs = chars(text)
  for i, ch in ipairs(cs) do
    if ch.b0 <= off and off < ch.b1 then
      if not is_word(ch.ch) then
        return nil
      end
      local a, z = i, i
      while a > 1 and is_word(cs[a - 1].ch) do
        a = a - 1
      end
      while z < #cs and is_word(cs[z + 1].ch) do
        z = z + 1
      end
      local s, e = cs[a].b0, cs[z].b1
      local word = text:sub(s + 1, e)
      local lead = #word:match('^@*')
      local path = word:sub(lead + 1):gsub('[%.,;:]+$', ''):gsub(':%d+$', ''):gsub(':%d+$', '')
      return path, s + lead, s + lead + #path
    end
  end
end

-- `path` as an existing file or directory: absolute, `~`-relative, or relative
-- to `cwd`. Returns its full path and type, or nil. Never a UNC path, which
-- Explorer would reach out to the named host for (and hand it your Windows
-- credentials) -- Claude itself won't open those either.
local function resolve(path, cwd)
  if path == '' or path:find('^[\\/][\\/]') then
    return nil
  end
  if path:find('^~[\\/]') then
    path = vim.env.USERPROFILE .. path:sub(2)
  elseif not path:find('^%a:[\\/]') and not path:find('^[\\/]') then
    path = cwd .. '\\' .. path
  end
  local stat = vim.uv.fs_stat(path)
  if stat then
    return (vim.fn.fnamemodify(path, ':p'):gsub('/', '\\')), stat.type
  end
end

-- Claude's working directory: the one its terminal started in, which Neovim
-- keeps in the buffer name (term://{cwd}//{pid}:{cmd}).
local function job_cwd(buf)
  local dir = api.nvim_buf_get_name(buf):match('^term://(.-)//%d+:')
  return dir and vim.fn.expand(dir) or vim.fn.getcwd()
end

-- What Claude runs for the same click: rundll32's URL handler (no shell, so a
-- `&` in the URL can't split the command) and `explorer /select,<path>`.
local function open(target, kind)
  local cmd = kind == 'url' and { 'rundll32', 'url.dll,FileProtocolHandler', target }
    or kind == 'directory' and { 'explorer', target }
    or { 'explorer', '/select,' .. target }
  pcall(vim.system, cmd, { detach = true })
end

-- Open the URL or path under `pos`, and flash it. A wrapped one is looked for
-- on the joined-up logical line; a path also on the clicked row alone, in case
-- the join picked up a neighbour it shouldn't have.
local function open_link(win, buf, pos)
  local info = vim.fn.getwininfo(win)[1]
  local text, pieces = logical(buf, pos[1], info.width - info.textoff)
  local off = to_offset(buf, pieces, pos)
  if not off then
    return
  end
  local kind
  local target, s, e = url_at(text, off)
  if target then
    kind = 'url'
  else
    local row = api.nvim_buf_get_lines(buf, pos[1] - 1, pos[1], false)[1]
    local alone = { { lnum = pos[1], skip = 0, start = 0 } }
    local cwd = job_cwd(buf)
    for _, try in ipairs({ { text, pieces }, { row, alone } }) do
      local at = to_offset(buf, try[2], pos)
      local path, ps, pe
      if at then
        path, ps, pe = path_at(try[1], at)
      end
      local full, ftype
      if path then
        full, ftype = resolve(path, cwd)
      end
      if full then
        target, kind, s, e, pieces = full, ftype, ps, pe, try[2]
        break
      end
    end
  end
  if not target then
    return
  end
  local s0 = { win = win, buf = buf, from = to_pos(buf, pieces, s), to = to_pos(buf, pieces, e - 1, true) }
  sel = s0
  redraw(win)
  vim.schedule(function()
    open(target, kind)
    vim.defer_fn(function()
      if sel == s0 then
        clear()
      end
    end, FLASH_MS)
  end)
end

-- Click-region handler (baseline.panetabs): a press in the Claude pane's text
-- area starts a selection and claims the rest of the gesture, or with Ctrl
-- opens what's under it. The press itself still does what the router does for
-- any terminal-pane click -- focus the pane in terminal-mode -- but without the
-- native click, which would drop it to normal mode first.
local function on_press(mp, key)
  local win = scrollguard.claude_win()
  local unit = UNITS[key]
  if not win or mp.winid ~= win or mp.line == 0 or not (unit or key == '<C-LeftMouse>') then
    return false
  end
  local buf = api.nvim_win_get_buf(win)
  if vim.bo[buf].buftype ~= 'terminal' then
    return false
  end
  if sel then
    redraw(sel.win)
    sel = nil
  end
  vim.schedule(function()
    if not api.nvim_win_is_valid(win) then
      return
    end
    if api.nvim_get_current_win() ~= win then
      api.nvim_set_current_win(win)
    end
    if vim.fn.mode() ~= 't' then
      vim.cmd('startinsert')
    end
  end)
  local pos = cell(win, mp)
  if not unit then
    open_link(win, buf, pos)
    return true
  end
  local from, to = unit_at(buf, unit, pos)
  sel = { win = win, buf = buf, unit = unit, press = pos, anchor = { from, to }, from = from, to = to, moved = unit ~= 'char' }
  redraw(win)
  return { drag = on_drag, release = on_release }
end

function M.setup()
  if not scrollguard.mouse_blocked then
    return
  end
  api.nvim_set_decoration_provider(ns, { on_win = on_win })
  require('baseline.panetabs').register_click_region('termselect', 30, on_press)
end

return M
