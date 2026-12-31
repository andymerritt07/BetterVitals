#!/bin/zsh
# Builds build/BetterVitals.app. Usage: scripts/build-app.sh [debug|release]
set -euo pipefail
cd "${0:A:h}/.."
config=${1:-release}
swift build -c "$config" --product BetterVitals
app=build/BetterVitals.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$(swift build -c "$config" --show-bin-path)/BetterVitals" "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"
if [[ ! -f Resources/AppIcon.icns ]]; then
  set_dir=build/AppIcon.iconset; mkdir -p "$set_dir"
  swift scripts/icon.swift "$set_dir"
  iconutil -c icns "$set_dir" -o Resources/AppIcon.icns
fi
cp Resources/AppIcon.icns "$app/Contents/Resources/"
# Set SIGN_ID to a signing identity to keep permissions across rebuilds; ad-hoc signatures change every time.
codesign --force --sign "${SIGN_ID:--}" --identifier local.bettervitals.app "$app"
echo "Built $app"
