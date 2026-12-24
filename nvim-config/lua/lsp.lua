-- lsp config

vim.lsp.enable({ 'lua_ls', 'rust_analyzer' })
vim.diagnostic.config({ virtual_text = true })
require('lsp_symbols')

vim.api.nvim_create_autocmd("LspAttach", {
  callback = function(ev)
    local client = vim.lsp.get_client_by_id(ev.data.client_id)
    if client ~= nil and client:supports_method("textDocument/completion") then
      -- サーバー指定の文字に加え、識別子の入力中にも補完候補を表示する。
      local provider = client.server_capabilities.completionProvider
      if type(provider) == "table" then
        local triggers = provider.triggerCharacters or {}
        for char in ("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"):gmatch(".") do
          if not vim.list_contains(triggers, char) then
            table.insert(triggers, char)
          end
        end
        provider.triggerCharacters = triggers
      end
      vim.lsp.completion.enable(true, client.id, ev.buf, { autotrigger = true })
    end
  end,
})
-- 補完候補を初期で選択しない
vim.cmd("set completeopt+=noselect")

