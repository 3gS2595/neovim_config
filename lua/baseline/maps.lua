local keymap = vim.keymap
vim.g.mapleader = ' ' -- sets leader to Space key

keymap.set('n', 'x', '"_x')

-- Increment/decrement
keymap.set('n', '+', '<C-a>')
keymap.set('n', '-', '<C-x>')

-- Delete a word backwards
keymap.set('n', 'dw', 'vb"_d')

-- Select all
keymap.set('n', '<C-a>', 'gg<S-v>G')

-- Tab navigation drives the per-pane buffer tabs (baseline.panetabs), NOT native
-- :tabpages: the whole layout (portrait, overlays, terminals) lives in a single
-- tabpage, so :tabnext/:tabprevious here would silently do nothing (one tabpage)
-- and :tabedit would swap in a broken second-tabpage layout. Point the intuitive
-- Tab / Shift-Tab at the real tabs; the Chrome-style bindings (<C-Tab>, <C-w>,
-- <C-t>, ...) live in baseline.panetabs.
keymap.set('n', '<Tab>', function() require('baseline.panetabs').nav(1) end, { desc = 'Next tab' })
keymap.set('n', '<S-Tab>', function() require('baseline.panetabs').nav(-1) end, { desc = 'Previous tab' })
-- Split window
keymap.set('n', 'ss', ':split<Return><C-w>w')
keymap.set('n', 'sv', ':vsplit<Return><C-w>w')
-- Move between panes with Ctrl+h/j/k/l (vim/tmux standard). Mapped in terminal
-- mode too, via <C-\><C-n> to leave terminal-insert first, so it works from
-- inside the Claude/shell terminals (most of the layout) -- not just file panes.
-- This shadows the shell's Ctrl+L (clear) / Ctrl+H (backspace) inside terminals;
-- type `clear` / use Backspace there instead -- except at the layout's edge,
-- where there is no pane that way to move to, so in terminal-mode the key goes
-- to the program instead of doing nothing. In the Claude pane (right edge, full
-- height) that gives back Ctrl+J (newline), Ctrl+K (delete to end of line) and
-- Ctrl+L (redraw).
--
-- The tree column is sandwiched by two 'portrait' scratch panes (baseline.portrait);
-- those heads are never a useful focus target, so directional motion SKIPS them and
-- only ever lands on the terminal, code, or file-tree panes.
local api = vim.api
local is_portrait = require('baseline.panes').is_portrait

-- Move focus one window in `dir`, but never leave the cursor on a portrait pane.
-- If the move lands on a portrait, keep going the SAME direction to step over it to
-- the next real pane (so up-from-terminal passes the head onto the tree, and
-- down-from-tree passes it onto the terminal). If nothing lies further that way, the
-- portrait's only real sibling is the tree it brackets, so fall back to the tree
-- window itself; failing that, stay put.
local function win_move(dir)
  local start = api.nvim_get_current_win()
  vim.cmd('wincmd ' .. dir)
  while is_portrait(api.nvim_get_current_win()) do
    local before = api.nvim_get_current_win()
    vim.cmd('wincmd ' .. dir)
    if api.nvim_get_current_win() == before then
      -- Can't advance past the head this way; land on the tree it sandwiches.
      local tree = require('baseline.portrait').tree_win()
      api.nvim_set_current_win(tree or start)
      return
    end
  end
end

for _, dir in ipairs({ 'h', 'j', 'k', 'l' }) do
  local ctrl = string.char(dir:byte() - 96)
  local move = function()
    local start = api.nvim_get_current_win()
    local term = vim.fn.mode() == 't'
    win_move(dir)
    if term and api.nvim_get_current_win() == start then
      pcall(api.nvim_chan_send, vim.b.terminal_job_id, ctrl)
    end
  end
  -- Terminal mode is covered directly: win_move drives the jump with `:wincmd`
  -- (an Ex command, which runs fine from terminal-insert -- unlike the keystroke
  -- <C-w>k), and switching away from a terminal leaves terminal-insert on its own.
  keymap.set({ 'n', 'v', 't' }, '<C-' .. dir .. '>', move)
end

-- Esc leaves terminal-insert for normal mode instantly. NOTE: this shadows Esc
-- inside terminal buffers (including the Claude pane and shells), so Esc no longer
-- reaches the program running there (e.g. Claude's Esc-to-interrupt).
keymap.set('t', '<Esc>', [[<C-\><C-n>]])
-- Shift+Esc feeds a real Esc to the terminal program instead (Claude's
-- Esc-to-interrupt/back). Needs the kitty keyboard protocol to be distinct
-- from plain Esc -- kitty and Neovim >=0.10 both speak it. Native Windows
-- Neovim can't negotiate it (keys arrive through ConPTY, which flattens
-- Shift+Esc to Esc, and likewise Ctrl+Tab / Ctrl+1..9 for baseline.panetabs),
-- so there the terminal emulator has to send these keys as explicit CSI-u
-- sequences -- e.g. WezTerm: SendString('\x1b[27;2u') on SHIFT+Escape.
if vim.fn.has('win32') == 0 then
  keymap.set('t', '<S-Esc>', '<Esc>')
else
  -- Windows: type these keys at the job as raw legacy bytes instead of letting
  -- Neovim's terminal encode them. Claude asks for the kitty keyboard protocol
  -- and Neovim's terminal honours that, switching Esc, Ctrl+<letter>,
  -- Alt+<key> and Shift+Tab to CSI-u encodings -- which ConPTY's input side
  -- silently drops, so none of them ever reach Claude (no Esc, no Shift+Tab
  -- mode cycling, no Ctrl+O / Ctrl+R, no Alt+P ...). The legacy bytes do get
  -- through, and are exactly what Neovim sends anyway to a program that never
  -- asked for kitty keys -- bar Shift+Enter, whose legacy byte is a bare CR,
  -- i.e. Enter: it types LF instead, which Claude takes as Ctrl+J (newline)
  -- and PSReadLine as "insert a line", the newline-without-submitting that
  -- Shift+Enter means there. (WezTerm has to send it as CSI-u for Neovim to
  -- see <S-CR> at all; ~/.wezterm.lua does, while Neovim is in front.)
  local raw = {
    ['<S-Esc>'] = '\27',
    ['<S-Tab>'] = '\27[Z',
    ['<C-BS>'] = '\8',
    ['<C-_>'] = '\31',
    ['<S-CR>'] = '\n',
    ['<C-CR>'] = '\r',
    ['<M-CR>'] = '\27\r',
    ['<M-BS>'] = '\27\127',
  }
  -- Ctrl+<letter>, minus the ones mapped for this config's own use in terminal
  -- mode (h/j/k/l pane moves above, w/t in baseline.panetabs) and the ones
  -- that ARE other keys (i = Tab, m = Enter).
  for ch in ('abcdefgnopqrsuvxyz'):gmatch('.') do
    raw['<C-' .. ch .. '>'] = string.char(ch:byte() - 96)
  end
  for ch in ('abcdefghijklmnopqrstuvwxyz0123456789'):gmatch('.') do
    raw['<M-' .. ch .. '>'] = '\27' .. ch
  end
  for lhs, bytes in pairs(raw) do
    keymap.set('t', lhs, function()
      pcall(api.nvim_chan_send, vim.b.terminal_job_id, bytes)
    end)
  end
end

-- Resize window. On Alt+arrows, not <C-w>+arrows: <C-w> alone is the Chrome
-- "close tab" shortcut (baseline.panetabs), and a <C-w><arrow> mapping would make
-- every <C-w> wait ~timeoutlen to disambiguate before closing.
keymap.set('n', '<A-Left>', '<C-w><')
keymap.set('n', '<A-Right>', '<C-w>>')
keymap.set('n', '<A-Up>', '<C-w>+')
keymap.set('n', '<A-Down>', '<C-w>-')

-- Terminal
keymap.set('n', 'tt', ':belowright split | terminal<CR>', { desc = 'Open terminal below' })
