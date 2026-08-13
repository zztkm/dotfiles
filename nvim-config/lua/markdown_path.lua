-- Markdown のリンク / 画像 URL で path 補完する
-- 例: ![alt](/images/|  → プロジェクトルート基準で images/ 配下を補完
-- ディレクトリは末尾 / 付きで候補に出し、確定後は中へ続けて補完する

local M = {}

---@return string
local function project_root()
  local git = vim.fs.root(0, '.git')
  if git then
    return git
  end
  return vim.fn.getcwd()
end

--- カーソル直前が markdown の ](path 形式なら path を返す
---@return string|nil path, integer|nil path_start_col1  path 先頭の 1-based byte column
local function link_path_at_cursor()
  local line = vim.api.nvim_get_current_line()
  local col1 = vim.fn.col('.')
  local before = line:sub(1, col1 - 1)

  local path = before:match('%]%(([^%)]*)$')
  if not path then
    return nil
  end

  -- http(s): / mailto: などは除外
  if path:match('^%a[%w%+%-%.]*:') then
    return nil
  end

  local path_start = col1 - #path
  return path, path_start
end

---@param path string
---@param path_start integer
---@return string abs_dir, string basename, integer startcol
local function resolve_completion(path, path_start)
  local root = project_root()
  local last_slash = path:match('.*()/') -- 1-based index of last '/'
  local dirname = last_slash and path:sub(1, last_slash) or ''
  local basename = last_slash and path:sub(last_slash + 1) or path
  local startcol = last_slash and (path_start + last_slash) or path_start

  local abs_dir
  if dirname:sub(1, 1) == '/' then
    -- /images/20260809/ → <project_root>/images/20260809
    abs_dir = vim.fs.joinpath(root, dirname:sub(2))
  elseif dirname == '' then
    abs_dir = path:sub(1, 1) == '/' and root or vim.fn.expand('%:p:h')
  else
    abs_dir = vim.fs.joinpath(vim.fn.expand('%:p:h'), dirname)
  end

  abs_dir = vim.fs.normalize(abs_dir)
  if abs_dir == '' then
    abs_dir = root
  end

  return abs_dir, basename, startcol
end

---@param abs_path string
---@return boolean
local function is_directory(abs_path)
  local stat = vim.uv.fs_stat(abs_path)
  return stat ~= nil and stat.type == 'directory'
end

---@param word string
---@param is_dir boolean
---@return table
local function make_item(word, is_dir)
  return {
    word = word,
    abbr = word,
    menu = is_dir and '[dir]' or '[file]',
    kind = is_dir and 'd' or 'f',
    -- Vim 側の再フィルタで dir（末尾 /）が落ちるのを防ぐ
    equal = 1,
    icase = 1,
  }
end

--- dir 直下のエントリを候補にする（ディレクトリは必ず末尾 /）
---@param dir string
---@param prefix string
---@param matches table[]
---@param seen table<string, boolean>
local function add_direct_matches(dir, prefix, matches, seen)
  local ok, entries = pcall(vim.fn.readdir, dir)
  if not ok or type(entries) ~= 'table' then
    return
  end

  for _, name in ipairs(entries) do
    if name:sub(1, 1) ~= '.' and vim.startswith(name:lower(), prefix:lower()) then
      local abs = vim.fs.joinpath(dir, name)
      local dir_entry = is_directory(abs)
      local word = dir_entry and (name .. '/') or name
      if not seen[word] then
        seen[word] = true
        matches[#matches + 1] = make_item(word, dir_entry)
      end
    end
  end
end

--- prefix が空でないとき、ネスト先も相対 path で拾う（ディレクトリ含む）
--- 例: prefix=2026 → 20260809/  /  prefix=a → 20260809/a.png
---@param dir string
---@param prefix string
---@param matches table[]
---@param seen table<string, boolean>
---@param max_depth integer
local function add_nested_matches(dir, prefix, matches, seen, max_depth)
  if prefix == '' or max_depth < 1 then
    return
  end

  local prefix_lower = prefix:lower()

  ---@param base string
  ---@param rel string
  ---@param depth integer
  local function walk(base, rel, depth)
    if depth > max_depth then
      return
    end
    local ok, entries = pcall(vim.fn.readdir, base)
    if not ok or type(entries) ~= 'table' then
      return
    end
    for _, name in ipairs(entries) do
      if name:sub(1, 1) ~= '.' then
        local child_rel = rel == '' and name or (rel .. '/' .. name)
        local abs = vim.fs.joinpath(base, name)
        local dir_entry = is_directory(abs)
        local word = dir_entry and (child_rel .. '/') or child_rel
        local name_match = vim.startswith(name:lower(), prefix_lower)
        local path_match = child_rel:lower():find(prefix_lower, 1, true) == 1
          or child_rel:lower():find('/' .. prefix_lower, 1, true) ~= nil

        if (name_match or path_match) and not seen[word] then
          seen[word] = true
          matches[#matches + 1] = make_item(word, dir_entry)
        end

        if dir_entry then
          walk(abs, child_rel, depth + 1)
        end
      end
    end
  end

  walk(dir, '', 1)
end

---@param dir string
---@param prefix string
---@return table[]
local function list_matches(dir, prefix)
  local matches = {}
  local seen = {}
  local stat = vim.uv.fs_stat(dir)
  if not stat or stat.type ~= 'directory' then
    return matches
  end

  add_direct_matches(dir, prefix, matches, seen)
  -- 直下に無いネスト path も、入力中の文字列で拾う
  add_nested_matches(dir, prefix, matches, seen, 4)

  table.sort(matches, function(a, b)
    local a_dir = a.kind == 'd'
    local b_dir = b.kind == 'd'
    if a_dir ~= b_dir then
      return a_dir
    end
    -- 浅い path を先に
    local a_depth = select(2, a.word:gsub('/', ''))
    local b_depth = select(2, b.word:gsub('/', ''))
    if a_depth ~= b_depth then
      return a_depth < b_depth
    end
    return a.word < b.word
  end)

  return matches
end

---@return boolean
function M.complete()
  if vim.fn.mode():sub(1, 1) ~= 'i' then
    return false
  end

  local path, path_start = link_path_at_cursor()
  if not path or not path_start then
    return false
  end

  local dir, basename, startcol = resolve_completion(path, path_start)
  local matches = list_matches(dir, basename)
  if #matches == 0 then
    if vim.fn.pumvisible() == 1 then
      -- 空ディレクトリに入ったあと親の候補が残らないようにする
      pcall(vim.fn.complete, startcol, {})
    end
    return false
  end

  local ok = pcall(vim.fn.complete, startcol, matches)
  return ok
end

local function complete_soon()
  vim.schedule(function()
    if vim.fn.mode():sub(1, 1) ~= 'i' then
      return
    end
    if not link_path_at_cursor() then
      return
    end
    M.complete()
  end)
end

local function should_autotrigger()
  local path = link_path_at_cursor()
  if not path then
    return false
  end
  -- パス区切り直後、または名前の途中で発火
  return path:match('/$') ~= nil or path:match('[^/]$') ~= nil
end

function M.setup_buffer()
  local buf = vim.api.nvim_get_current_buf()
  local group = vim.api.nvim_create_augroup('MarkdownPath_' .. buf, { clear = true })

  -- 1件だけのディレクトリ候補も menu に出す
  vim.opt_local.completeopt:append('menuone')

  vim.api.nvim_create_autocmd('TextChangedI', {
    group = group,
    buffer = buf,
    desc = 'Markdown link/image path completion',
    callback = function()
      if should_autotrigger() then
        complete_soon()
      end
    end,
  })

  -- ディレクトリを確定した直後に、その中身を続けて補完する
  vim.api.nvim_create_autocmd('CompleteDone', {
    group = group,
    buffer = buf,
    desc = 'Continue markdown path completion into directory',
    callback = function()
      local completed = vim.v.completed_item
      if type(completed) ~= 'table' or type(completed.word) ~= 'string' then
        return
      end
      if completed.word:sub(-1) ~= '/' then
        return
      end
      if link_path_at_cursor() then
        complete_soon()
      end
    end,
  })

  -- 手動: 組み込みのファイル補完の代わりにこちらを使う
  vim.keymap.set('i', '<C-x><C-f>', function()
    if M.complete() then
      return ''
    end
    return '<C-x><C-f>'
  end, { buffer = buf, expr = true, desc = 'Markdown path completion' })
end

function M.setup()
  vim.api.nvim_create_autocmd('FileType', {
    group = vim.api.nvim_create_augroup('MarkdownPathSetup', { clear = true }),
    pattern = { 'markdown', 'mdx', 'quarto' },
    desc = 'Enable markdown path completion',
    callback = function()
      M.setup_buffer()
    end,
  })
end

return M
