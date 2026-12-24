# OpenAI Usage Monitor

Codex の利用枠の残りを表示する、macOS 向けの非公式メニューバーアプリです。

## メニューバー

週間枠と5時間枠のうち、残りの少ないほうの枠名と残りの割合を表示します。

<img src="assets/screenshots/menu-bar.png" alt="メニューバーに5時間枠の残り42%を表示" width="106">

## 残量

詳細ウィンドウで、各枠の残りを割合とバーで確認できます。リセットの日時とリセットまでの時間も表示します。

<img src="assets/screenshots/remaining.png" alt="週間枠と5時間枠の残り、残量バー、リセット時刻" width="480">

## 推移

「推移」では、週間枠と5時間枠の残量を面グラフで確認できます。期間と集計間隔を切り替えられます。24時間表示では、5時間枠に「5時間前」の目印が出ます。履歴は Mac に保存されます。

<img src="assets/screenshots/history-v1.7.1.png" alt="週間枠と5時間枠の残量の推移を示す面グラフと「5時間前」の目印" width="480">

画像はサンプルデータで表示したものです。

## インストール

Apple Silicon Mac（macOS 13 以降）と、ChatGPT アカウントでログイン済みの Codex CLI が必要です。

[GitHub Releases](https://github.com/SATSUKIUM/codex-usage-monitor/releases/latest) から macOS 向け ZIP をダウンロードし、展開して `install.command` を実行します。アプリは `~/Applications` に入ります。更新する場合は、先にメニューバーから起動中のアプリを終了してください。

macOS が初回起動をブロックした場合は、[Apple の案内](https://support.apple.com/ja-jp/102445)を参照してください。
