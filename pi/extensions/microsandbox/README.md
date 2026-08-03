# microsandbox (Pi extension)

Pi の `bash` / `!` を [microsandbox](https://github.com/superradcompany/microsandbox) の microVM 内で実行する拡張です。

ホスト上の `pi` はそのまま動かし、シェルだけをゲストへルーティングします。`read` / `write` / `edit` / `grep` / `find` / `ls` はホスト直（ハイブリッド）。

## 要件

- Apple Silicon macOS（または microsandbox がサポートする環境）
- Node.js 22+
- `pi`（`@earendil-works/pi-coding-agent`）
- 初回起動時に OCI イメージの pull（既定: `python`）

## インストール

dotfiles の `./install.sh` が次を実行します。

```bash
cd pi/extensions/microsandbox
npm install
pi install "$(pwd)"
```

手動の場合も同じです。`microsandbox` npm パッケージの optional dependency 経由で platform バイナリ（`msb`）が入ります。

## 使い方

```bash
# プロジェクトディレクトリで起動（cwd が /workspace に bind される）
pi

# 一時的にだけ読み込む
pi -e ./pi/extensions/microsandbox

# ホスト bash に戻す
pi --no-msb
```

### コマンド

| コマンド | 内容 |
| --- | --- |
| `/msb` | status / stop / restart を選択 |
| `/msb status` | 有効状態・sandbox 名・イメージ・マウント先 |
| `/msb stop` | セッション中の sandbox を停止 |
| `/msb restart` | 停止して再起動 |

### 環境変数

| 変数 | 既定 | 内容 |
| --- | --- | --- |
| `MSB_IMAGE` | `python` | sandbox の OCI イメージ |

## 動作モデル

| 対象 | 実行場所 |
| --- | --- |
| `bash` ツール | microVM |
| ユーザーの `!` / `!!` | microVM |
| `read` / `write` / `edit` / `grep` / `find` / `ls` | ホスト |
| カスタム拡張・MCP ツール | ホスト（各自の実装次第） |

### Workspace

- ホストのセッション cwd をゲストの `/workspace` に bind mount
- 書き込みはホスト側に反映される
- bash の cwd がホスト workspace 外の場合は拒否する

### ライフサイクル

- `session_start` で sandbox 起動（失敗時はホスト bash にフォールバック）
- `session_shutdown` で停止
- sandbox 名は cwd 由来（`pi-msb-<basename>-<hash>`）で、同名は `replace()` で作り直す

### ネットワーク

microsandbox のデフォルト（egress 許可）のまま。`npm` / `git` 等を想定。

## 制限・注意

- **Cursor プロバイダ経由では効かない。** Cursor SDK 側のホスト bash が使われるため、この拡張の `bash` 差し替えは通りません。Pi ネイティブのツール経路（例: ollama 等）で有効です。
- ファイル系ツールはホスト権限のまま。隔離の主眼はエージェントが叩くシェル側です。
- microsandbox は beta。破壊的変更があり得ます。

## 関連

- SDK: https://docs.microsandbox.dev/sdk/typescript/sandbox
- Pi containerization 方針: `pi-coding-agent` の `docs/containerization.md`（Gondolin / Docker 等との比較）
