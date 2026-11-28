# Ubuntu の日本語入力環境 (fcitx5 + Mozc)

macOS 風に「ABC ↔ あいう」を切り替えられる構成のメモ。

最終更新: 2026-10-21

## 環境

| 項目 | 内容 |
|---|---|
| OS | Ubuntu 24.04.5 LTS |
| デスクトップ | GNOME 46 / X11 (Ubuntu on Xorg) |
| IM フレームワーク | fcitx5 5.1.7 |
| エンジン | fcitx5-mozc (Mozc 2.28.4715.102) |
| IM の選択 | im-config (`~/.xinputrc` に `run_im fcitx5`) |
| キーボード | HHKB Hybrid (JIS) / (マウス) Logitech PRO X 2 DEX |

セッション全体に次の環境変数が設定されている (im-config による)。

```
XMODIFIERS=@im=fcitx
GTK_IM_MODULE=fcitx
QT_IM_MODULE=fcitx
SDL_IM_MODULE=fcitx
CLUTTER_IM_MODULE=xim
```

## 目標とする挙動

- **変換** → あいう (Mozc を有効化)
- **無変換** → ABC (入力メソッドを無効化)
- **Ctrl+Space / 半角/全角** → トグル
- あいう入力中の **変換** は通常の変換として動く
- **Shift 単独** では切り替わらない (macOS と同じ)

## 設定ファイル

### `~/.config/fcitx5/config` (ホットキー部分)

```ini
[Hotkey]
# トリガーキーは「有効/無効」のトグルにする
EnumerateWithTriggerKeys=False

[Hotkey/TriggerKeys]
0=Control+space
1=Zenkaku_Hankaku
2=Hangul

[Hotkey/AltTriggerKeys]
# 空にする (Shift 単独の切替を無効化)

[Hotkey/EnumerateGroupForwardKeys]
0=Super+space

[Hotkey/EnumerateGroupBackwardKeys]
0=Shift+Super+space

[Hotkey/ActivateKeys]
0=Henkan_Mode
1=Hiragana_Katakana

[Hotkey/DeactivateKeys]
0=Muhenkan
1=Eisu_toggle
```

`ActivateKeys` / `DeactivateKeys` は「無効時のみ / 有効時のみ」発火する。
そのため、あいう入力中に変換キーを押しても fcitx5 は消費せず、Mozc にキーが渡って通常の変換になる。

### `~/.config/fcitx5/profile`

```ini
[Groups/0]
# Group Name
Name=デフォルト
# Layout
Default Layout=jp
# Default Input Method
DefaultIM=mozc

[Groups/0/Items/0]
# Name
Name=keyboard-jp
# Layout
Layout=

[Groups/0/Items/1]
# Name
Name=mozc
# Layout
Layout=

[GroupOrder]
0=デフォルト
```

ポイント:

- fcitx5 は **先頭の IM を「無効時の状態」**、**`DefaultIM` を「有効時の IM」** として扱う。
- `InputMethodGroup::setDefaultInputMethod()` は、先頭と同じ IM を `DefaultIM` に指定すると 2 番目の IM に置き換える実装になっている (5.1.7)。
- そのため `keyboard-jp` を 0 番目、`mozc` を 1 番目に置き、`DefaultIM=mozc` とする必要がある。
- `EnumerateWithTriggerKeys=False` にしないと、トリガーキーが IM の列挙になり「有効/無効」のトグルにならない。
- `canTrigger()` は IM が 2 つ以上ないと false になるので、`keyboard-jp` はグループに残しておく。

### Mozc (`~/.config/mozc/config1.db`)

`config1.db` は protobuf。GUI で変更する場合は `fcitx5-configtool` → Mozc → キーマップ から設定できる。

| 設定 | 値 |
|---|---|
| `session_keymap` | `MSIME` (2) |
| `shift_key_mode_switch` | `OFF` (0) |
| 変換 | 変換 (MS-IME 標準) |
| 無変換 | ひらがな/カタカナ切替 (MS-IME 標準) |

以前はカスタムキーマップで「変換 = IME オン / 無変換 = IME オフ」になっていたが、MS-IME に戻した。
カスタムキーマップのテーブル自体は `config1.db` 内に残っているが、`session_keymap=MSIME` のため参照されない。

## キーコードの実測値

| keycode | keysym | キー |
|---|---|---|
| 130 | `Henkan_Mode` | 変換 (HHKB) |
| 131 | `Muhenkan` | 無変換 (HHKB) |
| 100 | `Henkan_Mode` | 変換 (Logitech) |
| 102 | `Muhenkan` | 無変換 (Logitech) |
| 66 | `Eisu_toggle` | 英数 (Caps Lock 位置) |
| 101 | `Hiragana_Katakana` | かな |

キーボードによって keycode は違うが、keysym で束縛しているのでどちらでも動作する。

## 動作確認

```bash
# 現在の IM / 状態 (0=コンテキストなし, 1=inactive, 2=active)
fcitx5-remote -n
fcitx5-remote

# 総合診断
fcitx5-diagnose

# キーコードの確認 (押されたキーを raw イベントで見る)
xinput test-xi2 --root

# keycode → keysym の対応
xmodmap -pke | grep -E 'Henkan|Muhenkan|Eisu|Hiragana'
```

設定を反映するときは fcitx5 を再起動する。

```bash
fcitx5-remote -e          # 終了 (このとき設定ファイルを書き戻す)
setsid fcitx5 -r          # 起動
```

**注意:** fcitx5 は終了時に設定を書き戻すため、設定ファイルを直接編集する場合は
`fcitx5-remote -e` で停止してから編集し、そのあと起動すること。

## バックアップと復元

2026-10-21 時点のバックアップ:

```
~/.config/mozc/config1.db.bak-20261021-113900
~/.config/fcitx5/config.bak-20261021-113900
~/.config/fcitx5/profile.bak-20261021-113900
```

復元する場合:

```bash
fcitx5-remote -e
cp ~/.config/mozc/config1.db.bak-20261021-113900 ~/.config/mozc/config1.db
cp ~/.config/fcitx5/config.bak-20261021-113900   ~/.config/fcitx5/config
cp ~/.config/fcitx5/profile.bak-20261021-113900  ~/.config/fcitx5/profile
setsid fcitx5 -r
```

## 既知の注意点

### ibus との共存

`ibus` / `ibus-mozc` / `ibus-table*` がインストールされたままで、
`org.freedesktop.IBus.session.GNOME.service` も enabled。

ログイン時に ibus が起動を試み、fcitx5 が先に `org.freedesktop.IBus` を取得すると
ibus は終了する。このとき gnome-shell が次のエラーを繰り返す。

```
UnknownProperty: Unknown interface org.freedesktop.IBus or property Engines
```

fcitx5 の IBus フロントエンドが IBus の `Engines` を実装していないためで、
GNOME 側の入力ソース UI は機能しない (fcitx5 管理なので実害は限定的)。
競合を減らすなら `sudo apt remove ibus-mozc` などで日本語エンジンだけ外す。

### GTK2

`fcitx5-frontend-gtk2` が未インストール。GTK2 アプリでは日本語入力できない。
必要なら `sudo apt install fcitx5-frontend-gtk2`。

### snap アプリ

snap 内には `im-fcitx.so` (fcitx4 用) しかなく、`im-fcitx5.so` を持たない。
fcitx5 の Fcitx4 フロントエンドが有効なので動作する見込みだが、
Firefox などで日本語入力できるかは個別に確認したほうがよい。

### fcitx5 の起動

通常は im-config が X セッション開始時に起動する (`fcitx5 -d`)。
手動で再起動する場合は `fcitx5 -r -d`。
