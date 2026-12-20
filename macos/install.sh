#!/bin/bash
set -eu
cd "$(dirname "$0")"
./build.sh
app="/Applications/RemoteMac.app"
if [[ ! -w /Applications ]]; then
    app="$HOME/Applications/RemoteMac.app"
    mkdir -p "$HOME/Applications"
fi
if [[ -e "$app" ]] && [[ "$(defaults read "$app/Contents/Info" CFBundleIdentifier)" != com.minso.remotemac ]]; then
    echo "Another app occupies $app." >&2
    exit 1
fi
rsync -a --delete .build/RemoteMac.app/ "$app/"
codesign --verify --deep --strict "$app"

cli_target="$app/Contents/MacOS/TailRemote"
if [[ -d /opt/homebrew/bin && -w /opt/homebrew/bin ]]; then
    ln -sf "$cli_target" /opt/homebrew/bin/tailremote
    printf 'Installed %s (CLI: /opt/homebrew/bin/tailremote)\n' "$app"
else
    mkdir -p "$HOME/.local/bin"
    ln -sf "$cli_target" "$HOME/.local/bin/tailremote"
    printf 'Installed %s (CLI: %s/.local/bin/tailremote)\n' "$app" "$HOME"
fi
