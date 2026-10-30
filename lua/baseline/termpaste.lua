-- Pastes into the Claude pane, on the platform where they'd submit early.
--
-- Neovim wraps a paste into a terminal in bracketed-paste markers when the
-- program asked for them, so the program can tell pasted line breaks from a
-- typed Enter. On Windows 10 neither half survives ConPTY (see
-- baseline.scrollguard): Claude's request for bracketed paste never reaches
-- Neovim, and markers written to the job are stripped on the way in. So the
-- paste reaches Claude as typed keys, with each line break a CR -- Enter --
-- and a multi-line paste submits the prompt after its first line.
--
-- So there, the paste is typed at Claude with its line breaks as LF instead,
-- which Claude takes as Ctrl+J (newline): the whole paste lands in the prompt.
-- It is still typed, not pasted, so a long one comes in full rather than as a
-- collapsed [Pasted text] chip; Claude's own paste (Ctrl+V, which falls back
-- to the clipboard's text when it holds no image) does that.

local M = {}

local api = vim.api
local scrollguard = require('baseline.scrollguard')

function M.setup()
  if not scrollguard.mouse_blocked then
    return
  end
  local paste = vim.paste
  vim.paste = function(lines, phase)
    local win = api.nvim_get_current_win()
    local job = vim.b.terminal_job_id
    if not job or win ~= scrollguard.claude_win() then
      return paste(lines, phase)
    end
    -- A streamed paste arrives in chunks split on LF, each continuing the
    -- last chunk's final line, so joining each chunk on LF rebuilds the text.
    -- CRs (from CRLF clipboard text) would be Enter again: drop them.
    pcall(api.nvim_chan_send, job, (table.concat(lines, '\n'):gsub('\r', '')))
    return true
  end
end

return M
