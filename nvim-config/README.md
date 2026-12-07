# Neovim の検索キー

リポジトリ内でファイルを指定せずに `nvim` を起動しても、`\ff` でファイル、`\fg` で文字列、`\fs` でシンボルを検索できます。候補を入力で絞り込み、Enter でジャンプします。

`\fs` には **fzf** と **Universal Ctags（JSON 出力対応）** が必要です。Windows で Ctags が未導入なら、次を実行し、新しいターミナルで Neovim を起動してください。

```powershell
winget install --id UniversalCtags.Ctags -e
```

`\fs` は、Git ルート全体の追跡ファイルと無視されていない未追跡ファイルを検索します。Git 管理外ではカレントディレクトリを対象にし、ファイル一覧の取得には ripgrep を使います。LSP は不要で、候補は Ctags の対応言語と、ディスクに保存された内容に基づきます。

LSP が提供するシンボルを検索したい場合は、LSP が接続されたバッファで `\fS`（大文字の S）または `:LspWorkspaceSymbols` を使います。
