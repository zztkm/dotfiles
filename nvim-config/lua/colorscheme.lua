-- 'background' の変更で配色が再読み込みされても端末背景を使う。
vim.api.nvim_create_autocmd("ColorScheme", {
  callback = function()
    vim.api.nvim_set_hl(0, "Normal", { bg = "none" })
  end,
})

vim.cmd.colorscheme("catppuccin")

