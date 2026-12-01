#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}/build"
app="Реплика.app"
zip=replica-mac-arm64.zip
/usr/bin/codesign --verify --deep --strict "$app"
/usr/bin/ditto -c -k --norsrc --noextattr --noacl --keepParent "$app" "$zip"
unzip -tq "$zip"
shasum -a 256 "$zip" > "$zip.sha256"
