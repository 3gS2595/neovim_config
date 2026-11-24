-- One shared answer to "what kind of window is this?". These checks used to be
-- scattered -- filetype string compares in maps/winbar, `banner_edge` win-var
-- probes in sidebar/statusline/winbar, and three separate implementations of
-- "find the code view" -- each phrased slightly differently. "Find the Claude
-- pane" lives here too (scrollguard, termselect, termpaste and sidebar all need
-- it). A LEAF module
-- (requires nothing from baseline), so anything may use it.

local api = vim.api
local M = {}

-- A floating window (overlay chrome or a plugin popup).
function M.is_float(win)
  return api.nvim_win_get_config(win).relative ~= ''
end

-- One of baseline.banners' 1-column frame edge windows (tagged with the
-- window-local `banner_edge` var when banners creates them).
function M.is_edge(win)
  local ok, v = pcall(api.nvim_win_get_var, win, 'banner_edge')
  return ok and v == true
end

-- A baseline.portrait head pane (blank scratch window the kitty head draws over).
function M.is_portrait(win)
  return vim.bo[api.nvim_win_get_buf(win)].filetype == 'portrait'
end

-- A real tiled window: not a float and not a frame edge. The portrait square
-- and the tree still count -- they hold layout space; use is_portrait to skip
-- the head specifically.
function M.is_content(win)
  return not M.is_float(win) and not M.is_edge(win)
end

-- The code view: the leftmost normal-buffer (buftype '') content window, or
-- nil. This is the pane the sidebar re-splits collapsed panels off, and the
-- general "somewhere sane to land focus" target.
function M.code_win()
  local best
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if api.nvim_win_is_valid(w) and M.is_content(w) and vim.bo[api.nvim_win_get_buf(w)].buftype == '' then
      if not best or api.nvim_win_get_position(w)[2] < api.nvim_win_get_position(best)[2] then
        best = w
      end
    end
  end
  return best
end

-- The Claude pane: the right-hand terminal window baseline.layout builds, or
-- nil. Found by the window-local tag layout sets when it creates the pane, NOT
-- inferred from the buffer name: layout spawns a plain shell and TYPES the
-- claude command into it afterwards, so the terminal buffer's name is
-- permanently "...:/bin/zsh" (or whatever $SHELL is) -- it never contains
-- "claude".
function M.claude_win()
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    local ok, tagged = pcall(api.nvim_win_get_var, w, 'is_claude_pane')
    if ok and tagged then
      return w
    end
  end
  return nil
end

return M
