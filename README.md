# dotfiles

this is zztkm's dotfiles.

## Windows 版 Rex の設定

`install.bat` はサーバー用の Lua 設定を `%APPDATA%\rex` にリンクします。Windows クライアントの `%LOCALAPPDATA%\Superlogical\Rex\config.ini` はこのリポジトリで管理せず、インストーラーも変更しません。

## Ubuntu での設定

### 仮想デスクトップ操作

設定場所: 設定 > キーボード > キーボードショートカットの表示とカスタマイズ

- 左右のワークスペース移動
  - カテゴリ: ナビゲーション
    - 左のワークスペースへ切り替える: Ctrl + ←
    - 右のワークスペースへ切り替える: Ctrl + →
- 仮想デスクトップ一覧 (Mission Control風)
  - カテゴリ: システム (または検索で「アクティビティ」)
    - アクティビティ画面を表示する: Ctrl + ↑

### 日本語入力 (fcitx5 + Mozc)

macOS 風に「変換 → あいう / 無変換 → ABC」を切り替える構成。

- 変換: あいう
- 無変換: ABC
- Ctrl+Space / 半角/全角: トグル

詳細: [docs/ubuntu-japanese-ime.md](docs/ubuntu-japanese-ime.md)

キーボード環境: HHKB (JIS)

