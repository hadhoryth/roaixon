-- Line numbers
vim.opt.nu = true
vim.opt.relativenumber = true

-- Tabs & indentation
vim.opt.tabstop = 4
vim.opt.softtabstop = 4
vim.opt.shiftwidth = 4
vim.opt.expandtab = true
vim.opt.smartindent = true

-- No wrap
vim.opt.wrap = false

-- No backup (use git)
vim.opt.swapfile = false
vim.opt.backup = false
vim.opt.undodir = vim.fn.stdpath('data') .. '/undodir'
vim.opt.undofile = true

-- Search
vim.opt.hlsearch = true
vim.opt.incsearch = true
vim.opt.ignorecase = true
vim.opt.smartcase = true

-- Appearance
vim.opt.termguicolors = true
vim.opt.scrolloff = 8
vim.opt.signcolumn = 'yes'
vim.opt.colorcolumn = '100'
vim.opt.cursorline = true

-- Diagnostics: show the full message on its own line(s) under the code
-- (neovim's default only underlines + puts a sign in the gutter)
vim.diagnostic.config({
  virtual_lines = { current_line = true },
  underline = true,
  severity_sort = true,
  float = { border = 'rounded', source = true },
})

-- Performance
vim.opt.updatetime = 50
vim.opt.timeoutlen = 300

-- Split behavior
vim.opt.splitright = true
vim.opt.splitbelow = true

-- Better completion
vim.opt.completeopt = 'menuone,noselect'

-- Folding (treesitter-based)
vim.opt.foldmethod = 'expr'
vim.opt.foldexpr = 'v:lua.vim.treesitter.foldexpr()'
vim.opt.foldtext = '' -- show the real (highlighted) first line, e.g. the function signature
vim.opt.fillchars:append({ fold = ' ' })
-- Don't auto-open closed folds on h/l or ( { [[ motions (default includes hor,block)
vim.opt.foldopen = 'mark,percent,quickfix,search,tag,undo'
vim.opt.foldenable = false
vim.opt.foldlevel = 99

-- Allow project-local config
vim.opt.exrc = true

-- Filetypes
vim.filetype.add({
  extension = {
    tf = 'terraform',
    tfvars = 'terraform',
  },
  filename = {
    ['docker-compose.yml'] = 'yaml.docker-compose',
    ['docker-compose.yaml'] = 'yaml.docker-compose',
    ['Dockerfile'] = 'dockerfile',
  },
})
