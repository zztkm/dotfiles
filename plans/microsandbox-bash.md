# Plan: Pi 組み込みツールを microsandbox (SDK) で隔離する

## Context

- 目的: [microsandbox](https://github.com/superradcompany/microsandbox) で Pi の bash を microVM 内実行にする。
- **可否: できる。** TypeScript SDK (`microsandbox` npm) が bind mount / `exec` / セッション寿命を直接サポートする。
- 確定した要件:
  - 対象: **Pi**
  - 隔離範囲: **bash / `!` のみ**（ハイブリッド）。read/write/edit/grep/find/ls はホスト直
  - ライフサイクル: **セッション単位の永続 sandbox**（`session_start` で作成、`session_shutdown` で停止）
  - Workspace: **ホスト cwd を `/workspace` に bind mount**（bash からの書き込みはホストに反映）
  - ネットワーク: **許可**（npm / git 等）
  - 置き場所: `pi/extensions/microsandbox/` + `install.sh` で `pi install`
  - ベースイメージ: **`python`**
  - 実行経路: **SDK**（`microsandbox` npm）。CLI 単体は不要
- SDK について: **入れる。** 別途 CLI ラッパではなく、拡張依存として `microsandbox`（npm `^0.6.8`）を使う。platform optional deps 経由で `msb` も同梱。CLI 単体 install は任意の診断用。

## Approach

ホスト上の `pi` はそのまま。**bash（と `!`）だけ**を microsandbox ゲストへルーティングする。ファイル系ツールはホストのまま（bind mount で bash 側からも同じツリーが見える）。

1. `pi/extensions/microsandbox/` を追加（`pi.extensions` + `dependencies: { "microsandbox": "^0.6.8" }`）。
2. `session_start` で sandbox 起動:
   ```ts
   await Sandbox.builder(`pi-${safeName}`)
     .image("python")
     .volume("/workspace", (m) => m.bind(localCwd))
     .workdir("/workspace")
     .replace()
     .create();
   ```
3. `createBashTool` を `BashOperations.exec` 差し替えで上書き:
   - cwd をゲスト `/workspace`（またはホスト cwd → guest への remap）に写す
   - `sandbox.execStream` / `execWith` で stdout/stderr を `onData` に流す
   - abort / timeout をハンドルに接続
4. `pi.on("user_bash", …)` でも同じ `operations` を返す。
5. read/write/edit/grep/find/ls は **登録し直さない**（組み込みホスト実装のまま）。
6. `before_agent_start` で cwd 行を `/workspace (microsandbox bash; host files at …)` に補足。
7. `session_shutdown` で `sandbox.stop()`。
8. `/msb` コマンド（status / stop / restart）と `--no-msb` flag。
9. `install.sh`: 拡張 dir で `npm install` → `pi install "${PWD}/pi/extensions/microsandbox"`。

## Files to modify

- **新規** `pi/extensions/microsandbox/package.json`
- **新規** `pi/extensions/microsandbox/index.ts`
- **新規** `pi/extensions/microsandbox/.gitignore`（`node_modules/`）
- **変更** `install.sh` — npm install + `pi install`

## Reuse

| 何 | どこ |
| --- | --- |
| bash operations 差し替え | `pi-coding-agent` の `examples/extensions/ssh.ts` / `sandbox/index.ts` |
| `createBashTool` / `BashOperations` | `@earendil-works/pi-coding-agent` |
| session lifecycle / status UI | `examples/extensions/gondolin/index.ts`（bash 部分のみ参考） |
| パッケージ登録 | `pi/extensions/ds4-provider` + `install.sh` |
| SDK | `Sandbox.builder`, `.volume(..., m => m.bind(host))`, `.exec` / `.execStream` / `.shell` |

## Steps

- [x] `package.json`（peer `pi-coding-agent`、dep `microsandbox`）
- [x] `index.ts`: session で sandbox 起動/停止、bash + `user_bash` のみ差し替え
- [x] ホスト cwd ↔ `/workspace` の remap（cwd 外への bash cwd は拒否 or ゲスト絶対パス方針を明示）
- [x] ネットワークはデフォルト許可のまま
- [x] `install.sh` 更新
- [x] 手動検証

## Verification

1. 拡張 dir で `npm install`（`@superradcompany/microsandbox-darwin-arm64` が入る）
2. `pi -e ./pi/extensions/microsandbox` で起動
3. bash で `uname -a` / `pwd` → Linux + `/workspace`
4. bash でファイル作成 → ホスト cwd に見える（bind）
5. read/edit はホストのまま動作（変更が bash からも見える）
6. ゲスト破壊コマンドがホストホームを壊さない
7. セッション終了で sandbox 停止；`--no-msb` でホスト bash に戻る

## Notes / Constraints

- microsandbox beta（確認バージョン npm `0.6.8`）。
- Apple Silicon + Node 22+（この環境は適合）。
- **ハイブリッドの限界**: ファイルツールはホスト権限のまま。隔離の主眼は「エージェントが叩くシェル」側。より強い境界が必要なら後で guest-fs に寄せる。
- MCP / カスタム拡張ツールはホスト側のまま（Pi containerization と同趣旨）。
- 別途 `brew install msb` は不要。失敗時は `MSB_PATH` / platform package 明示 install。
