#!/bin/sh
# Builds OpenColor.app from OpenColor.swift and installs it. Run:  sh make-app.sh
set -e
cd "$(dirname "$0")"

fail() { echo "✕ $1" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || fail "This only works on a Mac."
xcrun --find swiftc >/dev/null 2>&1 || fail "Swift is missing. Run:  xcode-select --install   then try again."

ID=local.sidequests.nocamera
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
new="$tmp/OpenColor.app"
mkdir -p "$new/Contents/MacOS" "$new/Contents/Resources"

echo "Building (this can take a minute)..."
xcrun swiftc -O -suppress-warnings OpenColor.swift -o "$new/Contents/MacOS/OpenColor"
# Liquid Glass icon (needs Xcode 26 or later); otherwise the flat icon is used
icon="$tmp/icon"
mkdir -p "$icon"
if xcrun actool OpenColor.icon --compile "$icon" --app-icon OpenColor --platform macosx \
     --minimum-deployment-target 12.0 --output-partial-info-plist "$icon/partial.plist" \
     >"$icon/log" 2>&1 && [ -f "$icon/Assets.car" ]; then
  cp "$icon/Assets.car" "$new/Contents/Resources/"
  if [ -f "$icon/OpenColor.icns" ]; then cp "$icon/OpenColor.icns" "$new/Contents/Resources/"
  else cp OpenColor.icns "$new/Contents/Resources/"; fi
  echo "✓ Liquid Glass icon added"
else
  echo "! Couldn't build the Liquid Glass icon, using the flat one. Details:"
  tail -5 "$icon/log"
  cp OpenColor.icns "$new/Contents/Resources/"
fi
cp LICENSE "$new/Contents/Resources/"

cat > "$new/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>OpenColor</string>
  <key>CFBundleIdentifier</key><string>$ID</string>
  <key>CFBundleExecutable</key><string>OpenColor</string>
  <key>CFBundleIconFile</key><string>OpenColor</string>
  <key>CFBundleIconName</key><string>OpenColor</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force -s - "$new"

dest=/Applications
[ -w "$dest" ] || { dest="$HOME/Applications"; mkdir -p "$dest"; }
app="$dest/OpenColor.app"
# only replace an app this script made earlier
if [ -e "$app" ]; then
  old=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null || true)
  [ "$old" = "$ID" ] || fail "A different OpenColor.app is already in $dest. Move it first."
  rm -rf "$app"
fi
pkill -x NoCamera 2>/dev/null || true
pkill -x OpenColor 2>/dev/null || true
mv "$new" "$app"
# macOS ties Screen Recording permission to one exact build, so clear the old entry and let it ask again
tccutil reset ScreenCapture "$ID" >/dev/null 2>&1 || true
# remove the old NoCamera.app that this script made
for old_app in /Applications/NoCamera.app "$HOME/Applications/NoCamera.app"; do
  if [ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$old_app/Contents/Info.plist" 2>/dev/null)" = "$ID" ]; then
    rm -rf "$old_app" && echo "✓ Removed the old NoCamera.app"
  fi
done
touch "$app"   # nudge Finder to reload the icon
echo "✓ Done: $app"
open "$app"
