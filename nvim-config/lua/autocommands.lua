-- ファイルを開いたとき、前回閉じたときのカーソル位置へ戻す
-- （位置は shada の `"` マークに保存されている）
vim.api.nvim_create_autocmd('BufReadPost', {
  desc = 'Restore last cursor position',
  callback = function(args)
    -- 特殊バッファやコミットメッセージでは復元しない
    local buftype = vim.bo[args.buf].buftype
    local filetype = vim.bo[args.buf].filetype
    if buftype ~= '' or filetype == 'gitcommit' or filetype == 'gitrebase' then
      return
    end

    local mark = vim.api.nvim_buf_get_mark(args.buf, '"')
    local line_count = vim.api.nvim_buf_line_count(args.buf)
    local lnum, col = mark[1], mark[2]

    if lnum <= 0 or lnum > line_count then
      return
    end

    pcall(vim.api.nvim_win_set_cursor, 0, { lnum, col })
  end,
})
