#!/bin/zsh
# Builds "Atik Camera.app" (Apple Silicon; Atik's macOS library is arm64 only) and installs it in /Applications.
#   ./build.sh
set -e
cd "${0:A:h}"
swift build -c release --product AtikCamera
swift build -c release --product atikcheck
BIN="$(swift build -c release --product AtikCamera --show-bin-path)/AtikCamera"
APP="build/Atik Camera.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/AtikCamera"
# The Atik library and the libusb it needs travel inside the app, so no Homebrew is needed at run time.
cp Vendor/lib/libatikcameras.dylib Vendor/lib/libusb-1.0.0.dylib "$APP/Contents/Frameworks/"
install_name_tool -delete_rpath "$PWD/Vendor/lib" "$APP/Contents/MacOS/AtikCamera" 2>/dev/null || true
if [[ ! -f build/AppIcon.icns || tools/make_icon.swift -nt build/AppIcon.icns ]]; then
  T=$(mktemp -d); swift tools/make_icon.swift "$T/icon.png"
  mkdir "$T/AppIcon.iconset"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$T/icon.png" --out "$T/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((2*s)) $((2*s)) "$T/icon.png" --out "$T/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$T/AppIcon.iconset" -o build/AppIcon.icns; rm -rf "$T"
fi
cp build/AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>AtikCamera</string>
  <key>CFBundleIdentifier</key><string>local.atikcamera</string>
  <key>CFBundleName</key><string>Atik Camera</string>
  <key>CFBundleDisplayName</key><string>Atik Camera</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>$(git rev-list --count HEAD 2>/dev/null || echo 1)</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>FITS image</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>CFBundleTypeExtensions</key><array><string>fits</string><string>fit</string><string>fts</string></array>
  </dict></array>
</dict></plist>
PLIST
codesign --force -s - "$APP/Contents/Frameworks/libusb-1.0.0.dylib" "$APP/Contents/Frameworks/libatikcameras.dylib"
codesign --force -s - "$APP"
# Install in /Applications (writable by admin accounts), else in ~/Applications.
DEST=/Applications
[[ -w $DEST ]] || { DEST=~/Applications; mkdir -p $DEST; }
rm -rf "$DEST/Atik Camera.app"; ditto "$APP" "$DEST/Atik Camera.app"
echo "Installed $DEST/Atik Camera.app"
