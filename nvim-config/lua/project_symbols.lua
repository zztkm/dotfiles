-- Universal Ctags で、ファイルを開かずにプロジェクトのシンボルを収集する。
local M = {}

--- callback に検索ルートと Ctags のシンボル一覧を渡す。
function M.collect(callback)
  if vim.fn.executable('ctags') ~= 1 then
    vim.notify('Universal Ctags (ctags) が見つかりません', vim.log.levels.ERROR)
    return
  end

  local cwd = vim.fn.getcwd()
  local git_root = vim.fs.root(cwd, '.git')
  local root = git_root or cwd
  local list_cmd = git_root and { 'git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard', '--deduplicate' }
    or { 'rg', '--files', '--null' }
  if vim.fn.executable(list_cmd[1]) ~= 1 then
    vim.notify(list_cmd[1] .. ' が見つかりません', vim.log.levels.ERROR)
    return
  end

  vim.system(list_cmd, { cwd = root }, vim.schedule_wrap(function(list)
    if list.code ~= 0 and not (not git_root and list.code == 1) then
      vim.notify('シンボル検索用のファイル一覧を取得できません: ' .. vim.trim(list.stderr or ''), vim.log.levels.ERROR)
      return
    end

    local paths = {}
    for path in (list.stdout or ''):gmatch('([^%z]+)%z') do
      -- ctags -L は改行区切りで、末尾の空白を削り、"-" で始まる行をオプションとみなす。
      if not path:find('[\r\n]') and not path:find('%s$') then
        paths[#paths + 1] = './' .. path
      end
    end
    if #paths == 0 then
      callback(root, {})
      return
    end

    vim.system(
      { 'ctags', '--options=NONE', '--output-format=json', '--fields=+n', '--sort=no', '--links=no', '-f', '-', '-L', '-' },
      { cwd = root, stdin = table.concat(paths, '\n') .. '\n' },
      vim.schedule_wrap(function(result)
        if result.code ~= 0 then
          vim.notify('ctags の実行に失敗しました（JSON 対応の Universal Ctags が必要）: '
            .. vim.trim(result.stderr or ''), vim.log.levels.ERROR)
          return
        end

        local symbols = {}
        for line in (result.stdout or ''):gmatch('[^\n]+') do
          local ok, tag = pcall(vim.json.decode, line)
          if ok and type(tag) == 'table' and tag._type == 'tag' and tag.path and tag.name
            and type(tag.line) == 'number' and tag.line > 0 then
            symbols[#symbols + 1] = tag
          end
        end
        callback(root, symbols)
      end)
    )
  end))
end

return M
