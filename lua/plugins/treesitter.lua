return {
  {
    'nvim-treesitter/nvim-treesitter',
    -- The 'main' rewrite (requires 0.12+): no more configs.setup()/modules --
    -- the plugin only manages parser installs, and highlighting is started
    -- per buffer through core vim.treesitter.
    branch = 'main',
    build = ':TSUpdate',
    config = function()
      -- Async and a no-op for parsers already installed and current, so it's
      -- safe to run at every startup (parsers land in stdpath('data')/site).
      require('nvim-treesitter').install({
        'bash', 'css', 'fish', 'html', 'javascript', 'json', 'lua',
        'markdown', 'markdown_inline', 'php', 'regex', 'ruby',
        'toml', 'tsx', 'typescript', 'vue', 'yaml',
      })
      -- start() errors on filetypes without a parser; pcall makes it "enable
      -- highlight wherever a parser exists", like master's highlight module.
      vim.api.nvim_create_autocmd('FileType', {
        group = vim.api.nvim_create_augroup('TreesitterHighlight', { clear = true }),
        callback = function(args)
          pcall(vim.treesitter.start, args.buf)
        end,
      })
    end,
  },

  -- Auto-close/rename HTML tags. Only relevant while editing, so load on the
  -- first insert rather than sourcing its plugin file at startup (~14ms saved).
  { 'windwp/nvim-ts-autotag', event = 'InsertEnter', opts = {} },

  -- Embedded-language commentstring (consumed by Comment.nvim in editor.lua)
  {
    'JoosepAlviste/nvim-ts-context-commentstring',
    init = function()
      vim.g.skip_ts_context_commentstring_module = true
    end,
    opts = {
      enable_autocmd = false,
    },
  },
}
