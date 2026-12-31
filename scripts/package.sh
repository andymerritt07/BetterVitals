#!/bin/zsh
# Builds build/dist/BetterVitals-<version>.dmg for Apple silicon and Intel. Leaves build/BetterVitals.app alone.
set -euo pipefail
cd "${0:A:h}/.."
version=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
arches=(--arch arm64 --arch x86_64)
swift build -c release "${arches[@]}" --product BetterVitals
stage=build/dist/stage app=build/dist/stage/BetterVitals.app dmg=build/dist/BetterVitals-$version.dmg
rm -rf "$stage" "$dmg"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$(swift build -c release "${arches[@]}" --show-bin-path)/BetterVitals" "$app/Contents/MacOS/"
strip -S -x "$app/Contents/MacOS/BetterVitals"   # Debug symbols hold local file paths.
cp Resources/Info.plist "$app/Contents/"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
codesign --force --sign "${SIGN_ID:--}" --identifier local.bettervitals.app "$app"
ln -s /Applications "$stage/Applications"
hdiutil create -quiet -volname BetterVitals -srcfolder "$stage" -format UDZO "$dmg"
rm -rf "$stage"
echo "Built $dmg"
