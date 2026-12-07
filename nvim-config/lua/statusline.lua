-- カレントディレクトリごとのブランチ名キャッシュ
local branch_cache = {}

-- Vim のモード文字 → { 表示ラベル, ハイライト名 }
local mode_map = {
  n = { 'N', 'StatusLineModeNormal' },
  i = { 'I', 'StatusLineModeInsert' },
  v = { 'V', 'StatusLineModeVisual' },
  V = { 'VL', 'StatusLineModeVisual' },
  ['\22'] = { 'VB', 'StatusLineModeVisual' }, -- Ctrl-V
  c = { 'C', 'StatusLineModeCommand' },
  R = { 'R', 'StatusLineModeReplace' },
  t = { 'T', 'StatusLineModeTerminal' },
}

--- ステータスライン用のハイライトグループを定義する
local function define_highlights()
  -- Neovim が端末背景を検出できる場合は 'background' に反映される。
  local light = vim.o.background == 'light'
  local file = { fg = light and '#313244' or '#cdd6f4', ctermfg = light and 236 or 189 }
  local branch = { fg = light and '#45475a' or '#bac2de', ctermfg = light and 239 or 250 }
  local muted = { fg = light and '#585b70' or '#a6adc8', ctermfg = light and 241 or 247 }

  -- StatusLine / StatusLineNC の背景色はカラースキームに任せる。
  local defs = {
    StatusLineModeNormal = { fg = '#1e1e2e', bg = '#89b4fa', ctermfg = 234, ctermbg = 111, bold = true },
    StatusLineModeInsert = { fg = '#1e1e2e', bg = '#a6e3a1', ctermfg = 234, ctermbg = 151, bold = true },
    StatusLineModeVisual = { fg = '#1e1e2e', bg = '#cba6f7', ctermfg = 234, ctermbg = 183, bold = true },
    StatusLineModeCommand = { fg = '#1e1e2e', bg = '#fab387', ctermfg = 234, ctermbg = 216, bold = true },
    StatusLineModeReplace = { fg = '#1e1e2e', bg = '#f38ba8', ctermfg = 234, ctermbg = 211, bold = true },
    StatusLineModeTerminal = { fg = '#1e1e2e', bg = '#94e2d5', ctermfg = 234, ctermbg = 116, bold = true },
    StatusLineSep = muted,
    StatusLineBranch = branch,
    StatusLineFile = file,
    StatusLineInfo = muted,
  }
  for name, opts in pairs(defs) do
    vim.api.nvim_set_hl(0, name, opts)
  end
end

--- カレントディレクトリの Git ブランチ名を返す（結果はキャッシュする）
---@return string ブランチ名。リポジトリ外や取得失敗時は空文字
local function git_branch()
  local dir = vim.fn.getcwd()
  local cached = branch_cache[dir]
  if cached ~= nil then
    return cached
  end

  local branch = vim.fn.systemlist({ 'git', '-C', dir, 'branch', '--show-current' })[1]
  if vim.v.shell_error ~= 0 or not branch or branch == '' then
    branch = ''
  end

  branch_cache[dir] = branch
  return branch
end

--- ブランチ名キャッシュを破棄する
local function invalidate()
  branch_cache = {}
end

--- 指定ハイライトでテキストを囲んだ statusline 用文字列を返す
---@param name string ハイライトグループ名
---@param text string 表示テキスト
---@return string
local function hl(name, text)
  return '%#' .. name .. '#' .. text
end

--- セクション区切り（│）を返す
---@return string
local function sep()
  return hl('StatusLineSep', ' │ ')
end

--- ステータスライン全体の文字列を組み立てる（mode │ branch │ file … 行:列）
---@return string
function _G.Statusline()
  local mode = mode_map[vim.fn.mode()] or { vim.fn.mode(), 'StatusLineModeNormal' }
  local parts = {
    hl(mode[2], ' ' .. mode[1] .. ' '),
    sep(),
  }

  local branch = git_branch()
  if branch ~= '' then
    table.insert(parts, hl('StatusLineBranch', branch))
    table.insert(parts, sep())
  end

  table.insert(parts, hl('StatusLineFile', '%f%m'))
  table.insert(parts, '%=')
  table.insert(parts, hl('StatusLineInfo', '%l:%c '))

  return table.concat(parts)
end

define_highlights()

vim.api.nvim_create_autocmd('ColorScheme', {
  callback = define_highlights,
})

vim.api.nvim_create_autocmd({ 'DirChanged', 'FocusGained', 'BufEnter' }, {
  callback = invalidate,
})

vim.o.statusline = '%!v:lua.Statusline()'
