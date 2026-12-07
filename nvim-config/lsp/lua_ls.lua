-- SPDX-License-Identifier: Apache-2.0
--
-- Based on lsp/lua_ls.lua from neovim/nvim-lspconfig
-- https://github.com/neovim/nvim-lspconfig/blob/master/lsp/lua_ls.lua
--
-- Copyright Neovim contributors
--
-- Licensed under the Apache License, Version 2.0 (the "License");
-- you may not use this file except in compliance with the License.
-- You may obtain a copy of the License at
--
--     http://www.apache.org/licenses/LICENSE-2.0
--
-- Unless required by applicable law or agreed to in writing, software
-- distributed under the License is distributed on an "AS IS" BASIS,
-- WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
-- See the License for the specific language governing permissions and
-- limitations under the License.
--
-- Modifications: .git を優先し、on_init で Neovim runtime library を追加（settings.Lua を型安全に merge）。

local root_markers1 = {
  '.emmyrc.json',
  '.luarc.json',
  '.luarc.jsonc',
}
local root_markers2 = {
  '.luacheckrc',
  '.stylua.toml',
  'stylua.toml',
  'selene.toml',
  'selene.yml',
}

---@type vim.lsp.Config
return {
  cmd = { 'lua-language-server' },
  filetypes = { 'lua' },
  -- 他の LuaLS 設定から root_markers が読み込まれても、Git ルートを優先する。
  root_dir = function(bufnr, on_dir)
    local root = vim.fs.root(bufnr, '.git')
      or vim.fs.root(bufnr, root_markers1)
      or vim.fs.root(bufnr, root_markers2)
    on_dir(root)
  end,
  on_init = function(client)
    -- Prefer project .luarc.json(c) when present (except for the nvim config itself).
    if client.workspace_folders then
      local path = client.workspace_folders[1].name
      if
        path ~= vim.fn.stdpath('config')
        and (vim.uv.fs_stat(path .. '/.luarc.json') or vim.uv.fs_stat(path .. '/.luarc.jsonc'))
      then
        return
      end
    end

    -- settings.Lua は LSP 的には任意型なので、table に絞ってから merge する
    local current = client.config.settings.Lua
    if type(current) ~= 'table' then
      current = {}
    end

    client.config.settings.Lua = vim.tbl_deep_extend('force', current, {
      runtime = {
        version = 'LuaJIT',
        path = {
          'lua/?.lua',
          'lua/?/init.lua',
        },
      },
      workspace = {
        checkThirdParty = false,
        library = {
          vim.env.VIMRUNTIME,
        },
      },
    })
  end,
  settings = {
    Lua = {
      codeLens = { enable = true },
      hint = { enable = true, semicolon = 'Disable' },
    },
  },
}
