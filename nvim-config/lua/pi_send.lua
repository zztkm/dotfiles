-- Visual 選択 + コメントを、tmux 上の既存 pi ペインへ送る

--- 現在の tmux ペイン ID を返す。tmux 外なら nil
---@return string|nil
local function current_pane_id()
  if vim.env.TMUX == nil or vim.env.TMUX == '' then
    return nil
  end
  local id = vim.fn.systemlist({ 'tmux', 'display-message', '-p', '#{pane_id}' })[1]
  if vim.v.shell_error ~= 0 or not id or id == '' then
    return nil
  end
  return id
end

--- Visual 選択のテキストと位置情報を返す
---@return { text: string, start_line: integer, end_line: integer, path: string, filetype: string }|nil
local function get_visual_selection()
  local s = vim.fn.getpos('v')
  local e = vim.fn.getpos('.')
  local srow, scol = s[2], s[3]
  local erow, ecol = e[2], e[3]

  if srow == 0 or erow == 0 then
    return nil
  end

  if srow > erow or (srow == erow and scol > ecol) then
    srow, erow = erow, srow
    scol, ecol = ecol, scol
  end

  local mode = vim.fn.mode()
  local lines
  if mode == 'V' then
    lines = vim.api.nvim_buf_get_lines(0, srow - 1, erow, false)
  elseif mode == '\22' then -- Ctrl-V
    lines = {}
    for row = srow, erow do
      local line = vim.api.nvim_buf_get_lines(0, row - 1, row, false)[1] or ''
      local c1 = math.min(scol, ecol)
      local c2 = math.max(scol, ecol)
      table.insert(lines, line:sub(c1, c2))
    end
  else
    lines = vim.api.nvim_buf_get_text(0, srow - 1, scol - 1, erow - 1, ecol, {})
  end

  if not lines or #lines == 0 then
    return nil
  end

  local text = table.concat(lines, '\n')
  if text == '' then
    return nil
  end

  local path = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ':.')
  if path == '' then
    path = '[No Name]'
  end

  return {
    text = text,
    start_line = srow,
    end_line = erow,
    path = path,
    filetype = vim.bo.filetype ~= '' and vim.bo.filetype or 'text',
  }
end

--- コメントと参照位置から pi へ送るプロンプトを組み立てる（コード本文は載せない）
---@param comment string
---@param sel { text: string, start_line: integer, end_line: integer, path: string, filetype: string }
---@return string
local function build_prompt(comment, sel)
  local loc = string.format('%s:%d-%d', sel.path, sel.start_line, sel.end_line)
  if comment == '' then
    return loc
  end
  return comment .. '\n\n' .. loc
end

--- 同一ウィンドウ内の pi ペイン候補を列挙する（自分自身は除外）
---@return { id: string, label: string }[]
local function find_pi_panes()
  local self_id = current_pane_id()
  local rows = vim.fn.systemlist({
    'tmux',
    'list-panes',
    '-F',
    '#{pane_id}\t#{pane_current_command}\t#{pane_title}',
  })
  if vim.v.shell_error ~= 0 then
    return {}
  end

  local panes = {}
  for _, row in ipairs(rows) do
    local id, cmd, title = row:match('^(%S+)\t([^\t]*)\t(.*)$')
    if id and id ~= self_id then
      local cmd_l = (cmd or ''):lower()
      local title_l = (title or ''):lower()
      -- pi は pane_current_command が node になり、タイトルは「π - <cwd>」形式
      local is_pi = cmd_l == 'pi'
        or title_l:find('π', 1, true) ~= nil
        or title_l:match('%f[%w]pi%f[%W]')
        or (cmd_l == 'node' and title_l:match('pi'))
      if is_pi then
        table.insert(panes, {
          id = id,
          label = string.format('%s  %s  %s', id, cmd, title),
        })
      end
    end
  end
  return panes
end

--- テキストを tmux buffer 経由で対象ペインへ貼り付ける（Enter は送らない）
--- -p で bracketed paste にする。これがないと改行が Enter 扱いになり、行ごとに送信される。
---@param pane string
---@param text string
---@return boolean ok
---@return string|nil err
local function send_via_paste(pane, text)
  local outfile = vim.fn.tempname()
  local ok_write = pcall(vim.fn.writefile, vim.split(text, '\n', { plain = true }), outfile)
  if not ok_write then
    return false, '一時ファイルへの書き込みに失敗しました'
  end

  local buf_name = 'nvim-pi-send'
  local load = vim.fn.system({ 'tmux', 'load-buffer', '-b', buf_name, outfile })
  pcall(vim.fn.delete, outfile)
  if vim.v.shell_error ~= 0 then
    return false, 'tmux load-buffer に失敗: ' .. (load or '')
  end

  -- -p: bracketed paste（\e[200~...\e[201~）。改行を送信キーにしない
  local paste = vim.fn.system({ 'tmux', 'paste-buffer', '-dp', '-b', buf_name, '-t', pane })
  if vim.v.shell_error ~= 0 then
    return false, 'tmux paste-buffer に失敗: ' .. (paste or '')
  end

  return true, nil
end

--- 選択範囲を一時ファイルにし、@path + コメントだけをペインへ送る
---@param pane string
---@param comment string
---@param sel { text: string, start_line: integer, end_line: integer, path: string, filetype: string }
---@return boolean ok
---@return string|nil err
local function send_via_atfile(pane, comment, sel)
  local ext = sel.filetype ~= '' and sel.filetype or 'txt'
  -- filetype がそのまま拡張子にならない場合もあるが、中身が読めれば足りる
  local outfile = string.format('%s/nvim-pi-%d-%s.%s', vim.fn.stdpath('cache'), vim.fn.getpid(), os.time(), ext)

  local body = {
    string.format('-- source: %s:%d-%d', sel.path, sel.start_line, sel.end_line),
    '',
    sel.text,
  }
  local ok_write = pcall(vim.fn.writefile, body, outfile)
  if not ok_write then
    return false, '一時ファイルへの書き込みに失敗しました'
  end

  local parts = { '@' .. outfile }
  if comment ~= '' then
    table.insert(parts, '')
    table.insert(parts, comment)
  end
  table.insert(parts, '')
  table.insert(parts, string.format('（参照: %s:%d-%d）', sel.path, sel.start_line, sel.end_line))

  return send_via_paste(pane, table.concat(parts, '\n'))
end

--- ペインを解決してからプロンプトを送る
---@param comment string
---@param sel { text: string, start_line: integer, end_line: integer, path: string, filetype: string }
local function send_to_pane(comment, sel)
  local fixed = vim.g.pi_tmux_pane
  local function dispatch(pane)
    local mode = vim.g.pi_send_mode or 'paste'
    local ok, err
    if mode == 'atfile' then
      ok, err = send_via_atfile(pane, comment, sel)
    else
      ok, err = send_via_paste(pane, build_prompt(comment, sel))
    end
    if ok then
      vim.notify('pi へペーストしました → ' .. pane, vim.log.levels.INFO)
    else
      vim.notify(err or 'pi への送信に失敗しました', vim.log.levels.ERROR)
    end
  end

  if type(fixed) == 'string' and fixed ~= '' then
    dispatch(fixed)
    return
  end

  local panes = find_pi_panes()
  if #panes == 0 then
    vim.notify('同一ウィンドウ内に pi ペインが見つかりません', vim.log.levels.ERROR)
    return
  end
  if #panes == 1 then
    dispatch(panes[1].id)
    return
  end

  vim.ui.select(panes, {
    prompt = '送信先の pi ペイン',
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if choice then
      dispatch(choice.id)
    end
  end)
end

--- Visual 選択をコメント付きで pi へ送るエントリポイント
local function send_selection_to_pi()
  if vim.env.TMUX == nil or vim.env.TMUX == '' then
    vim.notify('tmux セッション内で実行してください', vim.log.levels.ERROR)
    return
  end
  if vim.fn.executable('tmux') ~= 1 then
    vim.notify('tmux が見つかりません', vim.log.levels.ERROR)
    return
  end

  local sel = get_visual_selection()
  if not sel then
    vim.notify('選択範囲が空です', vim.log.levels.WARN)
    return
  end

  -- Visual を終了してから入力 UI を出す
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'nx', false)

  vim.ui.input({ prompt = 'pi comment: ' }, function(comment)
    if comment == nil then
      return -- キャンセル
    end
    send_to_pane(vim.trim(comment), sel)
  end)
end

vim.keymap.set('x', '<leader>sp', send_selection_to_pi, {
  silent = true,
  desc = '選択範囲をコメント付きで pi へ送信',
})
