vim.opt.cursorline = true
vim.opt.termguicolors = true
vim.opt.winblend = 0
vim.opt.wildoptions = 'pum'
vim.opt.pumblend = 5
vim.opt.background = 'dark'

-- Only show the cursorline in the focused window
local cursorline_focus = vim.api.nvim_create_augroup('cursorline_focus', { clear = true })
vim.api.nvim_create_autocmd({ 'WinEnter', 'FocusGained' }, {
  group = cursorline_focus,
  callback = function()
    -- Skip scratch/structural windows (portrait panes, banners) that keep it off
    if vim.bo.buftype == '' then
      vim.wo.cursorline = true
    end
  end,
})
vim.api.nvim_create_autocmd({ 'WinLeave', 'FocusLost' }, {
  group = cursorline_focus,
  callback = function()
    vim.wo.cursorline = false
  end,
})

-- Briefly highlight yanked text using the "Visual" highlight group
vim.api.nvim_create_autocmd('TextYankPost', {
  group = vim.api.nvim_create_augroup('highlight_yank', { clear = true }),
  callback = function()
    vim.hl.on_yank({ higroup = 'Visual', timeout = 100 })
  end,
})
