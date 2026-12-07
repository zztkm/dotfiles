-- 自前 fzf ファインダ（ファイル検索 / ライブ grep / シンボル検索）

--- Git 管理下なら git ls-files、それ以外は find でファイル一覧コマンドを返す
---@return string
local function file_list_cmd()
  local inside = vim.fn.systemlist({ 'git', 'rev-parse', '--is-inside-work-tree' })[1]
  if vim.v.shell_error == 0 and inside == 'true' then
    return 'git ls-files --cached --others --exclude-standard'
  end
  return [[find . -type f -not -path '*/.git/*']]
end

--- ファイルプレビュー用コマンド（bat があれば強調表示）
---@return string
local function file_preview_cmd()
  if vim.fn.executable('bat') == 1 then
    return 'bat --color=always --style=numbers --line-range=:200 {}'
  end
  return 'head -n 200 {}'
end

--- grep 結果（file:line:col:text）用プレビュー。該当行付近を表示する
---@return string?
local function grep_preview_cmd()
  if vim.fn.executable('bat') == 1 then
    return 'bat --color=always --style=numbers --highlight-line {2} {1}'
  end
  if vim.fn.executable('sed') == 1 then
    return 'sed -n {2},+20p {1}'
  end
end

--- フローティングターミナルで fzf を起動し、選択行を on_select に渡す
---@param opts { title: string, fzf_cmd: string, lines?: string[], on_select: fun(line: string) }
local function open_fzf(opts)
  if vim.fn.executable('fzf') ~= 1 then
    vim.notify('fzf が見つかりません（PATH を確認してください）', vim.log.levels.ERROR)
    return
  end

  local target_win = vim.api.nvim_get_current_win()

  local width = math.max(40, math.floor(vim.o.columns * 0.8))
  local height = math.max(10, math.floor(vim.o.lines * 0.8))
  local row = math.floor((vim.o.lines - height) / 2)
  local col = math.floor((vim.o.columns - width) / 2)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'

  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    style = 'minimal',
    border = 'rounded',
    title = opts.title,
    title_pos = 'center',
    width = width,
    height = height,
    row = row,
    col = col,
    zindex = 50,
  })

  vim.keymap.set('t', '<Esc>', '<C-\\><C-n>:close!<CR>', { buffer = buf, silent = true })

  local outfile = vim.fn.tempname()
  local cmd = opts.fzf_cmd .. ' > ' .. vim.fn.shellescape(outfile)
  local infile
  if opts.lines then
    infile = vim.fn.tempname()
    vim.fn.writefile(opts.lines, infile)
    cmd = cmd .. ' < ' .. vim.fn.shellescape(infile)
  end

  local closed = false
  local function cleanup()
    if closed then
      return
    end
    closed = true
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end

  local job = vim.fn.jobstart(cmd, {
    term = true,
    on_exit = function(_, code)
      vim.schedule(function()
        cleanup()
        if infile then
          vim.fn.delete(infile)
        end

        if code ~= 0 then
          pcall(vim.fn.delete, outfile)
          return
        end

        if vim.fn.filereadable(outfile) ~= 1 then
          return
        end

        local lines = vim.fn.readfile(outfile)
        pcall(vim.fn.delete, outfile)

        local line = lines[1]
        if not line or line == '' then
          return
        end

        if vim.api.nvim_win_is_valid(target_win) then
          vim.api.nvim_set_current_win(target_win)
          opts.on_select(line)
        end
      end)
    end,
  })

  if job <= 0 then
    cleanup()
    if infile then
      vim.fn.delete(infile)
    end
    vim.fn.delete(outfile)
    vim.notify('fzf を起動できませんでした', vim.log.levels.ERROR)
    return
  end

  vim.cmd.startinsert()
end

--- fzf でファイルを選び、カレントバッファで開く
local function find_files()
  open_fzf({
    title = ' fzf: files ',
    fzf_cmd = string.format(
      '%s | fzf --height=100%% --layout=reverse --border --preview=%s --preview-window=right:50%%',
      file_list_cmd(),
      vim.fn.shellescape(file_preview_cmd())
    ),
    on_select = function(path)
      vim.cmd.edit(vim.fn.fnameescape(path))
    end,
  })
end

--- fzf + rg のライブ grep。選択行のファイル・行へジャンプする
local function live_grep()
  if vim.fn.executable('rg') ~= 1 then
    vim.notify('rg (ripgrep) が見つかりません（PATH を確認してください）', vim.log.levels.ERROR)
    return
  end

  -- 入力のたびに rg を再実行（初期は空。打ち始めると候補が出る）
  local rg = [[rg --column --line-number --no-heading --color=always --smart-case -- {q} || exit 0]]
  local fzf_cmd = string.format(
    [[fzf --ansi --disabled --height=100%% --layout=reverse --border --delimiter : --prompt %s --bind %s]],
    vim.fn.shellescape('rg> '),
    vim.fn.shellescape('change:reload:' .. rg)
  )

  local preview = grep_preview_cmd()
  if preview then
    fzf_cmd = fzf_cmd .. ' --preview ' .. vim.fn.shellescape(preview) .. ' --preview-window=right:50%:+{2}-/2'
  else
    fzf_cmd = fzf_cmd .. ' --no-preview'
  end

  open_fzf({
    title = ' fzf: grep ',
    fzf_cmd = fzf_cmd,
    on_select = function(line)
      -- ripgrep 形式: path:line:col:text（Windows ドライブレター対策で後ろから分割しない）
      local path, lnum, col = line:match('^([^:]+):(%d+):(%d+):')
      if not path then
        path, lnum = line:match('^([^:]+):(%d+):')
        col = '1'
      end
      if not path or not lnum then
        vim.notify('grep 結果を解析できません: ' .. line, vim.log.levels.WARN)
        return
      end

      vim.cmd.edit(vim.fn.fnameescape(path))
      vim.api.nvim_win_set_cursor(0, { tonumber(lnum), math.max(0, tonumber(col) - 1) })
      vim.cmd('normal! zz')
    end,
  })
end

--- Ctags でリポジトリ（Git 管理外なら cwd）の定義を集め、fzf で絞り込む。
local function find_symbols()
  if vim.fn.executable('fzf') ~= 1 then
    vim.notify('fzf が見つかりません（PATH を確認してください）', vim.log.levels.ERROR)
    return
  end

  local origin_win = vim.api.nvim_get_current_win()
  local origin_buf = vim.api.nvim_get_current_buf()
  require('project_symbols').collect(function(root, symbols)
    if vim.api.nvim_get_current_win() ~= origin_win or vim.api.nvim_get_current_buf() ~= origin_buf then
      return
    end
    if #symbols == 0 then
      vim.notify('シンボルが見つかりません', vim.log.levels.INFO)
      return
    end

    local lines = {}
    for i, tag in ipairs(symbols) do
      local display = string.format('%s  [%s]  %s:%d', tag.name, tag.kind or '?', tag.path, tag.line)
      lines[i] = i .. '\t' .. vim.fn.strtrans(display)
    end
    open_fzf({
      title = ' fzf: project symbols ',
      fzf_cmd = 'fzf --height=100% --layout=reverse --border --with-nth=2.. --delimiter ' .. vim.fn.shellescape([[\t]]),
      lines = lines,
      on_select = function(line)
        local tag = symbols[tonumber(line:match('^%d+')) or 0]
        if tag then
          local path = vim.fs.normalize(vim.fs.joinpath(root, tag.path))
          vim.cmd("normal! m'")
          vim.cmd.edit({ args = { path }, magic = { file = false } })
          vim.api.nvim_win_set_cursor(0, { math.min(tag.line, vim.api.nvim_buf_line_count(0)), 0 })
          vim.cmd('normal! zvzz')
        end
      end,
    })
  end)
end

vim.keymap.set('n', '<leader>fs', find_symbols, {
  silent = true,
  desc = 'fzf + Universal Ctags でプロジェクトのシンボル検索',
})

vim.keymap.set('n', '<leader>ff', find_files, {
  silent = true,
  desc = 'fzf でファイル検索',
})

vim.keymap.set('n', '<leader>fg', live_grep, {
  silent = true,
  desc = 'fzf + rg で grep',
})
