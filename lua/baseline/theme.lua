-- The single source of truth for the custom UI chrome's look: glyphs, palette,
-- the float z-index ladder, and shared display-width helpers. Every chrome
-- module (banners, panetabs, sidebar, statusline, portrait) reads from here at
-- paint time, so changing a value here -- or live via :BaselineTheme -- reskins
-- the whole UI at once. This module is a LEAF: it requires nothing from
-- baseline, so anything may depend on it without load-order worries.

local M = {}

M.glyphs = {
  heart = '♡', -- the separator/frame glyph everything tiles
  vbar = '│', -- alternates with the heart down vertical runs
  hdash = '─', -- doubled per gap in horizontal runs (cells are ~2x taller than wide)
  fill = '♡──', -- horizontal tile: winbar banner, tab-row fill, statusline row
  -- pane tabs (baseline.panetabs)
  tab_tl = '╭',
  tab_tr = '╮',
  tab_top = '─',
  tab_side = '│',
  tab_close = '×',
  -- collapse handles (baseline.sidebar)
  tree_close = '◂', -- tree open: click to collapse (column slides left)
  tree_open = '▸', -- tree collapsed: click to expand
  bottom_close = '▾', -- terminal open: click to collapse (pane slides down)
  bottom_open = '▴', -- terminal collapsed: click to expand
  code_close = '◂', -- code column open: click to collapse (Claude takes the screen)
  code_open = '▸', -- code column collapsed: click to expand
}

M.palette = {
  pink = '#ff5f87', -- separators, frame, inactive tabs, fills
  orange = '#ff6600', -- active tab, insert mode
  gold = '#ffd24a', -- grabbed tab, sidebar arrows
  white = '#ffffff', -- grab-pulse peak
  red = '#ff5555', -- tab close ×
  dark_red = '#870000', -- normal mode
  yellow = '#aaaa00', -- replace/command modes
  purple = '#be19e8', -- visual mode
}

-- The float z-index ladder, in one place instead of magic numbers whose
-- meaning lives in comments citing each other across four files. Everything
-- of ours except the collapse handles stays BELOW `plugin` (Neovim's default
-- float zindex, what telescope/noice open at) so real popups cover the chrome
-- -- and baseline.portrait uses the same boundary to decide which floats clip
-- the kitty head.
M.Z = {
  separator = 30, -- banners' vertical separator columns
  tabtops = 35, -- panetabs' ╭──╮ outline row
  junction = 36, -- banners' junction/cap floats (their heart wins at crossings)
  modeblock = 37, -- statusline's mode block (wins over both where they cross)
  plugin = 50, -- Neovim's float default: the chrome/popup boundary
  handle = 60, -- sidebar's collapse arrows (above all of the above)
}

-- Display-width helpers, shared so every module measures multibyte glyphs the
-- same way -----------------------------------------------------------------

function M.dw(s)
  return vim.fn.strdisplaywidth(s)
end

-- Truncate/pad `s` to exactly `w` display columns (multibyte-safe).
function M.trunc(s, w)
  local out, used = {}, 0
  for _, ch in ipairs(vim.fn.split(s, '\\zs')) do
    local cw = M.dw(ch)
    if used + cw > w then
      break
    end
    out[#out + 1], used = ch, used + cw
  end
  if used < w then
    out[#out + 1] = string.rep(' ', w - used)
  end
  return table.concat(out)
end

-- `pattern` repeated to exactly `w` display columns (truncated mid-pattern).
function M.tile(pattern, w)
  if w <= 0 then
    return ''
  end
  if not pattern or pattern == '' then
    return string.rep(' ', w)
  end
  return M.trunc(pattern:rep(math.ceil(w / math.max(1, M.dw(pattern)))), w)
end

-- Live reskinning ------------------------------------------------------------
--
-- Modules whose paint caches bake in a glyph or colour register a hook here;
-- M.set runs every hook after merging overrides so caches flush and repaints
-- fire. ColorScheme-driven highlight re-application is NOT enough on its own:
-- banners memoizes built lines and the pooled floats skip repaints whose
-- signatures haven't changed, so a glyph swap must invalidate those too.

local hooks = {}

function M.on_change(name, fn)
  hooks[name] = fn
end

-- Merge `overrides` ({glyphs = {...}, palette = {...}}) into the theme and
-- notify every registered module. Unknown keys are rejected so a typo'd
-- :BaselineTheme argument fails loudly instead of silently doing nothing.
function M.set(overrides)
  for group, values in pairs(overrides or {}) do
    local target = M[group]
    if group ~= 'glyphs' and group ~= 'palette' then
      vim.notify('[theme] unknown group: ' .. tostring(group), vim.log.levels.WARN)
    else
      for k, v in pairs(values) do
        if target[k] == nil then
          vim.notify('[theme] unknown ' .. group .. ' key: ' .. tostring(k), vim.log.levels.WARN)
        else
          target[k] = v
        end
      end
    end
  end
  -- Derived glyphs: swapping the heart also re-derives the default fill tile
  -- unless the caller overrode fill explicitly in the same call.
  if overrides and overrides.glyphs and overrides.glyphs.heart and not overrides.glyphs.fill then
    M.glyphs.fill = M.glyphs.heart .. M.glyphs.hdash .. M.glyphs.hdash
  end
  for _, fn in pairs(hooks) do
    pcall(fn)
  end
end

function M.setup()
  -- :BaselineTheme key=value ... -- keys resolve against glyphs first, then
  -- palette (their key sets are disjoint). No arguments prints the theme.
  --   :BaselineTheme heart=★ pink=#89b4fa
  vim.api.nvim_create_user_command('BaselineTheme', function(opts)
    if #opts.fargs == 0 then
      print(vim.inspect({ glyphs = M.glyphs, palette = M.palette }))
      return
    end
    local overrides = { glyphs = {}, palette = {} }
    for _, arg in ipairs(opts.fargs) do
      local k, v = arg:match('^([%w_]+)=(.+)$')
      if not k then
        vim.notify('[theme] expected key=value, got: ' .. arg, vim.log.levels.WARN)
      elseif M.glyphs[k] ~= nil then
        overrides.glyphs[k] = v
      else
        overrides.palette[k] = v -- M.set warns on unknown keys
      end
    end
    M.set(overrides)
  end, {
    nargs = '*',
    desc = 'Reskin the UI chrome live: :BaselineTheme heart=★ pink=#89b4fa',
    complete = function()
      local keys = {}
      for k in pairs(M.glyphs) do
        keys[#keys + 1] = k .. '='
      end
      for k in pairs(M.palette) do
        keys[#keys + 1] = k .. '='
      end
      table.sort(keys)
      return keys
    end,
  })
end

return M
