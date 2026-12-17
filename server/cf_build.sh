#!/usr/bin/env bash
# Cloudflare Workers Builds 的建置步驟：在 CF 的建置機上裝 Flutter、建出網頁版（../build/web），
# 接著由部署指令 `npx wrangler deploy` 連同 Worker 一起上線。
# CF 後台設定：Root directory = server、Build command = bash cf_build.sh、Deploy command = npx wrangler deploy
# 本機不需要跑這支（本機照舊在專案根目錄 flutter build web）。
set -euo pipefail

# 與本機開發用的版本一致；升級 Flutter 時這裡要一起改。
FLUTTER_VERSION="3.44.1"

cd "$(dirname "$0")/.."

if [ ! -x "$HOME/flutter/bin/flutter" ]; then
  git clone --depth 1 --branch "$FLUTTER_VERSION" https://github.com/flutter/flutter.git "$HOME/flutter"
fi
export PATH="$HOME/flutter/bin:$PATH"

flutter --version
flutter pub get
# 音檔網址的內容雜湊：每次部署都重算，換過音檔不會漏更新。
dart run tool/gen_audio_versions.dart
flutter build web --release --no-wasm-dry-run
# Flutter 會自動產生含 App 版本號的 version.json，網站用不到，不對外公開。
rm -f build/web/version.json
