#!/bin/zsh
set -eu
APP_NAME="OpenAI Usage Monitor.app"
SOURCE="${0:A:h}/dist/$APP_NAME"
DEST="$HOME/Applications/$APP_NAME"

if [[ ! -d "$SOURCE" ]]; then
  printf 'ビルド済みアプリが見つかりません。Releases の配布 ZIP を使うか、先に ./build.sh を実行してください。\n' >&2
  exit 1
fi

if [[ -e "$DEST" || -L "$DEST" ]]; then
  if [[ -L "$DEST" ]] || [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$DEST/Contents/Info.plist" 2>/dev/null)" != "local.kashima.openai-usage-monitor" ]]; then
    printf '配置先に同名の項目があります。先に別の場所へ移動してください。\n%s\n' "$DEST" >&2
    exit 1
  fi
fi

mkdir -p "${DEST:h}"
STAGING=$(mktemp -d "${DEST:h}/.openai-usage-monitor-install.XXXXXX")
cleanup() {
  if [[ -d "$STAGING/previous" && ! -e "$DEST" ]]; then
    if ! mv "$STAGING/previous" "$DEST"; then
      printf '旧版のアプリは %s に残っています。\n' "$STAGING/previous" >&2
      return
    fi
  fi
  rm -rf -- "$STAGING"
}
trap cleanup EXIT
ditto "$SOURCE" "$STAGING/$APP_NAME"
if [[ -d "$DEST" ]]; then
  mv "$DEST" "$STAGING/previous"
fi
mv "$STAGING/$APP_NAME" "$DEST"
open "$DEST"
printf '配置先: %s\n' "$DEST"
