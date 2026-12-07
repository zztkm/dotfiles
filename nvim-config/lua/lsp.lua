-- lsp config

vim.lsp.enable('lua_ls')
vim.diagnostic.config({ virtual_text = true })
require('lsp_symbols')

vim.api.nvim_create_autocmd("LspAttach", {
  callback = function(ev)
    local client = vim.lsp.get_client_by_id(ev.data.client_id)
    if client ~= nil and client:supports_method("textDocument/completion") then
      vim.lsp.completion.enable(true, client.id, ev.buf, { autotrigger = true })
    end
  end,
})
-- 補完候補を初期で選択しない
vim.cmd("set completeopt+=noselect")

