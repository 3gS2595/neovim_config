-- The pooled float engine: every chrome float class exists at its themed
-- z-index, rebuilds through a live theme swap, and the mode block tracks
-- mode changes through the pool.
local t = dofile('tests/helpers.lua')

-- Floats by zindex class, with first-line content.
local function floats()
  local by_z = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local cfg = vim.api.nvim_win_get_config(w)
    if cfg.relative ~= '' then
      local z = cfg.zindex or 50
      by_z[z] = by_z[z] or {}
      local line = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, 1, false)[1] or ''
      table.insert(by_z[z], line)
    end
  end
  return by_z
end

vim.defer_fn(function()
  vim.cmd('doautocmd WinResized')
  vim.defer_fn(function()
    local Z = require('baseline.theme').Z
    local f = floats()
    t.check('separator floats exist (Z.separator)', #(f[Z.separator] or {}) > 0, tostring(#(f[Z.separator] or {})))
    t.check('junction/cap floats exist (Z.junction)', #(f[Z.junction] or {}) > 0, tostring(#(f[Z.junction] or {})))
    t.check('tab-top floats exist (Z.tabtops)', #(f[Z.tabtops] or {}) > 0, tostring(#(f[Z.tabtops] or {})))
    t.check('mode block exists (Z.modeblock)', #(f[Z.modeblock] or {}) == 1, (f[Z.modeblock] or {})[1])
    t.check('sidebar handles exist (Z.handle)', #(f[Z.handle] or {}) == 2, tostring(#(f[Z.handle] or {})))
    local sep = (f[Z.separator] or {})[1] or ''
    t.check('separator float contains heart', sep:find('♡', 1, true) ~= nil, sep)
    local top = (f[Z.tabtops] or {})[1] or ''
    t.check('tab top contains outline glyph', top:find('╭', 1, true) ~= nil, top)

    -- Live theme swap must flush the pools and rebuild with the new glyph.
    pcall(vim.cmd, 'BaselineTheme heart=★')
    vim.defer_fn(function()
      vim.cmd('doautocmd WinResized')
      vim.defer_fn(function()
        local f2 = floats()
        local sep2 = (f2[Z.separator] or {})[1] or ''
        t.check('separators rebuilt with star', sep2:find('★', 1, true) ~= nil, sep2)
        t.check('handles rebuilt', #(f2[Z.handle] or {}) == 2, tostring(#(f2[Z.handle] or {})))

        -- Mode block repaints through the pool on a mode change. At boot the
        -- layout lands in the Claude terminal (TERMINAL); switching to the
        -- code window flips it to NORMAL.
        local mode1 = (f2[Z.modeblock] or {})[1] or ''
        vim.api.nvim_set_current_win(require('baseline.panes').code_win())
        vim.defer_fn(function()
          local mode2 = (floats()[Z.modeblock] or {})[1] or ''
          t.check(
            'mode block repaints on mode change',
            mode1 ~= mode2 and mode1 ~= '' and mode2 ~= '',
            mode1 .. ' -> ' .. mode2
          )
          t.finish()
        end, 300)
      end, 200)
    end, 200)
  end, 300)
end, 3000)
