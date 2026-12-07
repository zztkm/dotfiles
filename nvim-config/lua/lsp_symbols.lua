local api = vim.api
local method = 'workspace/symbol'
local ns = api.nvim_create_namespace('workspace-symbol-picker')

local function workspace_symbols()
  local origin_win = api.nvim_get_current_win()
  local origin_buf = api.nvim_get_current_buf()
  local function has_provider()
    return #vim.lsp.get_clients({ bufnr = origin_buf, method = method }) > 0
  end

  if not has_provider() then
    vim.notify('このバッファにワークスペースシンボル検索対応の LSP がありません', vim.log.levels.WARN)
    return
  end

  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  local width = math.max(1, math.floor(vim.o.columns * 0.8) - 2)
  local height = math.max(2, math.min(12, vim.o.lines - 5))
  local win = api.nvim_open_win(buf, true, {
    relative = 'editor',
    style = 'minimal',
    border = 'rounded',
    title = ' LSP: workspace symbols ',
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height - 2) / 2)),
    col = math.floor((vim.o.columns - width - 2) / 2),
  })
  vim.wo[win].wrap = false

  local items, selected = {}, 1
  local query, generation, cancel_request = '', 0, nil
  local closed = false

  local function render(status)
    local lines = {}
    if status then
      lines[1] = { { status, 'Comment' } }
    else
      local visible = height - 1
      local first = math.max(1, math.min(selected - math.floor(visible / 2), #items - visible + 1))
      for i = first, math.min(#items, first + visible - 1) do
        lines[#lines + 1] = { { items[i].label, i == selected and 'PmenuSel' or 'NormalFloat' } }
      end
    end
    api.nvim_buf_set_extmark(buf, ns, 0, 0, {
      id = 1,
      right_gravity = false,
      virt_text = { { '> ', 'Special' } },
      virt_text_pos = 'inline',
      virt_lines = lines,
    })
  end

  local function invalidate_request()
    generation = generation + 1
    if cancel_request then
      cancel_request()
      cancel_request = nil
    end
  end

  local function close(after_close)
    if closed then
      return
    end
    closed = true
    invalidate_request()
    if api.nvim_get_current_win() == win then
      vim.cmd.stopinsert()
    end
    -- Insert モードを抜ける際のカーソル移動が、ジャンプ先に適用されないようにする。
    vim.schedule(function()
      if api.nvim_win_is_valid(win) then
        api.nvim_win_close(win, true)
      end
      if after_close then
        after_close()
      end
    end)
  end

  local function update()
    if closed then
      return
    end
    local text = api.nvim_buf_get_lines(buf, 0, -1, false)
    local input = table.concat(text, ' ')
    if #text > 1 then
      api.nvim_buf_set_lines(buf, 0, -1, false, { input })
      api.nvim_win_set_cursor(win, { 1, #input })
    end

    local next_query = vim.trim(input)
    if next_query == query then
      return
    end
    query = next_query
    items, selected = {}, 1
    invalidate_request()
    if query == '' then
      render('シンボル名を入力')
      return
    end
    render('検索中…')

    -- 入力が止まってから検索し、キャンセル済みの応答は反映しない。
    local request_generation = generation
    vim.defer_fn(function()
      if closed or generation ~= request_generation then
        return
      end
      if not has_provider() then
        render('検索に使える LSP がありません')
        return
      end
      cancel_request = vim.lsp.buf_request_all(origin_buf, method, { query = next_query }, function(results)
        if closed or generation ~= request_generation then
          return
        end

        local had_error = false
        for client_id, response in pairs(results) do
          local client = vim.lsp.get_client_by_id(client_id)
          had_error = had_error or response.error ~= nil or response.err ~= nil
          for _, symbol in ipairs(client and response.result or {}) do
            local location = symbol.location
            if location and location.uri and location.range then
              local path = location.uri:match('^file:') and vim.uri_to_fname(location.uri) or location.uri
              local kind = vim.lsp.protocol.SymbolKind[symbol.kind] or '?'
              local label = string.format('[%s] %s   %s:%d', kind, symbol.name,
                vim.fn.fnamemodify(path, ':.'), location.range.start.line + 1)
              items[#items + 1] = {
                label = vim.fn.strtrans(label),
                location = location,
                encoding = client.offset_encoding,
              }
            end
          end
        end
        render(#items == 0 and (had_error and '検索に失敗しました' or '候補なし') or nil)
      end)
    end, 150)
  end

  local function move(delta)
    if #items > 0 then
      selected = (selected - 1 + delta) % #items + 1
      render()
    end
  end

  local function jump()
    update()
    local item = items[selected]
    if not item then
      return
    end
    close(function()
      if not api.nvim_win_is_valid(origin_win) then
        return
      end
      api.nvim_set_current_win(origin_win)
      vim.cmd("normal! m'")
      local target = vim.uri_to_bufnr(item.location.uri)
      vim.bo[target].buflisted = true
      api.nvim_win_set_buf(origin_win, target)
      local pos = item.location.range.start
      local row = math.min(pos.line + 1, api.nvim_buf_line_count(target))
      local line = api.nvim_buf_get_lines(target, row - 1, row, false)[1]
      local col = vim.str_byteindex(line, item.encoding, pos.character, false)
      api.nvim_win_set_cursor(origin_win, { row, col })
      vim.cmd('normal! zv')
    end)
  end

  api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'TextChangedP' }, { buffer = buf, callback = update })
  api.nvim_create_autocmd('WinLeave', {
    buffer = buf,
    once = true,
    callback = function() close() end,
  })

  local map = { buffer = buf, nowait = true, silent = true }
  for _, key in ipairs({ '<Down>', '<C-n>' }) do
    vim.keymap.set({ 'n', 'i' }, key, function() move(1) end, map)
  end
  for _, key in ipairs({ '<Up>', '<C-p>' }) do
    vim.keymap.set({ 'n', 'i' }, key, function() move(-1) end, map)
  end
  vim.keymap.set({ 'n', 'i' }, '<CR>', jump, map)
  vim.keymap.set({ 'n', 'i' }, '<Esc>', close, map)
  vim.keymap.set({ 'n', 'i' }, '<C-c>', close, map)

  render('シンボル名を入力')
  vim.cmd.startinsert()
end

api.nvim_create_user_command('LspWorkspaceSymbols', workspace_symbols, {
  desc = 'LSP でワークスペースのシンボルをライブ検索',
})
vim.keymap.set('n', '<leader>fS', workspace_symbols, {
  silent = true,
  desc = 'LSP でワークスペースのシンボル検索',
})
