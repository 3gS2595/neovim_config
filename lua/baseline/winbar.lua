-- Native per-window winbar (the top row of each pane): LSP diagnostics +
-- nvim-navic breadcrumb on the focused, untagged pane (help/quickfix/etc.),
-- otherwise just baseline.panetabs' own row -- buffer tabs on tagged panes
-- (code/terminal), the heart banner fallback everywhere else. Replaces
-- lualine's `winbar`/`inactive_winbar` tables now that lualine is gone.
--
-- The expression is applied WINDOW-LOCALLY (M.apply), never via the global
-- 'winbar': 'winbar' is global-local, so with a global expression EVERY window
-- reserves the row and an empty local value silently falls back to the global
-- -- the file tree and portrait squares were stuck with a blank top row they
-- could not opt out of. With the global left empty, '' really means "no row".
--
-- vim.g.statusline_winid is Neovim's documented way to know which window a
-- statusline/winbar %{%...%} expression is being evaluated FOR --
-- nvim_get_current_win() would just return the globally focused window,
-- which is wrong for every window's winbar except the focused one.

local M = {}

local DIAG_ORDER = {
  { vim.diagnostic.severity.ERROR, ' ', 'DiagnosticError' },
  { vim.diagnostic.severity.WARN, ' ', 'DiagnosticWarn' },
  { vim.diagnostic.severity.INFO, ' ', 'DiagnosticInfo' },
  { vim.diagnostic.severity.HINT, ' ', 'DiagnosticHint' },
}

local function diagnostics(buf)
  local counts = {}
  for _, d in ipairs(vim.diagnostic.get(buf)) do
    counts[d.severity] = (counts[d.severity] or 0) + 1
  end
  local parts = {}
  for _, o in ipairs(DIAG_ORDER) do
    local n = counts[o[1]]
    if n and n > 0 then
      parts[#parts + 1] = '%#' .. o[3] .. '#' .. o[2] .. n
    end
  end
  return table.concat(parts, ' ')
end

-- nvim-navic returns a string with its OWN inline %#Group# highlights already
-- embedded (it's built specifically to be dropped into a statusline/winbar
-- verbatim), so we just pass it through.
local function navic(buf)
  local ok, nav = pcall(require, 'nvim-navic')
  if not ok or not nav.is_available(buf) then
    return ''
  end
  return nav.get_location({}, buf)
end

function M.render()
  -- g:statusline_winid is unset (nil, not even 0) outside a real statusline/
  -- winbar redraw -- e.g. our own :redrawstatus! from a BufDelete autocmd
  -- during teardown -- so nvim_win_is_valid would error on a nil arg.
  local win = vim.g.statusline_winid or 0
  if not vim.api.nvim_win_is_valid(win) then
    return ''
  end
  local buf = vim.api.nvim_win_get_buf(win)
  local panetabs = require('baseline.panetabs')
  local tabs = panetabs.winbar(win)

  -- Diagnostics/navic only belong on the focused, untagged pane -- tabbed
  -- panes want their tab row flush left, and an unfocused pane showing LSP
  -- context for a buffer you're not looking at is just noise.
  if panetabs.is_tabbed(win) or win ~= vim.api.nvim_get_current_win() then
    return tabs
  end

  local diag, nav = diagnostics(buf), navic(buf)
  local left = table.concat(
    vim.tbl_filter(function(s) return s ~= '' end, { diag, nav }),
    ' '
  )
  return (left ~= '' and left .. ' ' or '') .. tabs
end

local EXPR = "%{%v:lua.require('baseline.winbar').render()%}"

-- The local winbar `win` should carry:
--   nil  -> leave the window alone: floats (they never render a global winbar,
--           and plugins own their floats' options) and the banner edge windows
--           (baseline.banners sets its own 1-cell values there -- the row is
--           the frame's top corner)
--   ''   -> no row: the file tree and portrait squares, so their content
--           starts right under the tree box's heart cap
--   EXPR -> everything else (tabs on tagged panes, banner/diag elsewhere)
local function desired(win)
  if vim.api.nvim_win_get_config(win).relative ~= '' then
    return nil
  end
  local ok, is_edge = pcall(vim.api.nvim_win_get_var, win, 'banner_edge')
  if ok and is_edge then
    return nil
  end
  -- baseline.sidebar sets this while a pane is collapsed so its tab row (winbar)
  -- animates away with the pane instead of lingering as a 1-row strip.
  local okc, collapsed = pcall(vim.api.nvim_win_get_var, win, 'sidebar_no_winbar')
  if okc and collapsed then
    return ''
  end
  local ft = vim.bo[vim.api.nvim_win_get_buf(win)].filetype
  if ft == 'NvimTree' or ft == 'portrait' then
    return ''
  end
  return EXPR
end

-- (Re)apply the local winbar for `win`. Wired to the autocmds in M.setup; the
-- case that makes this load-bearing is nvim_win_set_buf, which RESETS the
-- window-local 'winbar' (baseline.panetabs.close_buf swaps buffers with it) --
-- the BufWinEnter it fires routes back here to restore the row.
function M.apply(win)
  if not vim.api.nvim_win_is_valid(win) then
    return
  end
  local want = desired(win)
  if want and vim.api.nvim_get_option_value('winbar', { scope = 'local', win = win }) ~= want then
    vim.api.nvim_set_option_value('winbar', want, { scope = 'local', win = win })
  end
end

function M.setup()
  local group = vim.api.nvim_create_augroup('BaselineWinbar', { clear = true })

  -- Track the row's presence per window. Splits inherit the local value on
  -- their own; these cover fresh windows, buffers swapped into existing ones
  -- (BufWinEnter also fires after nvim_win_set_buf's option reset, see
  -- M.apply), late role changes (TermOpen) and late filetypes (the tree /
  -- portrait buffers get their ft after first display).
  vim.api.nvim_create_autocmd(
    { 'WinNew', 'BufWinEnter', 'TermOpen', 'FileType', 'CmdwinEnter' },
    {
      group = group,
      callback = function(args)
        for _, win in ipairs(vim.fn.win_findbuf(args.buf)) do
          M.apply(win)
        end
      end,
    }
  )
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    M.apply(win)
  end
  -- Neovim redraws the winbar on its own for most normal editing (typing,
  -- cursor moves, buffer/window switches) AND whenever a window is resized --
  -- the winbar expression is re-evaluated at the new width, so WinResized /
  -- VimResized are deliberately absent here (a forced redrawstatus! per drag
  -- tick just doubled the repaint work during resizes). These cover the cases
  -- that can change OUR content with nothing else forcing a repaint: async
  -- diagnostics landing, a buffer being added/removed/renamed, a structural
  -- layout change, or (via CursorHold) anything missed while idle.
  vim.api.nvim_create_autocmd({
    'DiagnosticChanged', 'BufAdd', 'BufDelete', 'BufWritePost', 'TermOpen',
    'WinNew', 'WinClosed', 'TabEnter', 'CursorHold',
  }, {
    group = group,
    callback = function()
      vim.cmd('redrawstatus!')
    end,
  })
end

return M
