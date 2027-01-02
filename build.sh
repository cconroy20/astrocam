#!/bin/zsh
# Builds Astrocam.app and Astrocam.dmg (Apple Silicon only, ad-hoc signed).
#   ./build.sh            build/Astrocam.app and build/Astrocam.dmg
#   ./build.sh install    the same, then copy the app to /Applications (or ~/Applications)
# Needs tools/build-deps.sh to have run: it builds Aravis, GLib and their libraries for macOS 14 into Vendor/deps
# (the script runs here if Vendor/deps is missing). Those libraries are copied into the app, and so are the Atik and
# ZWO libraries, so the app needs nothing from Homebrew at run time.
set -e
cd "${0:A:h}"
export PATH=/opt/homebrew/bin:$PATH
[[ $(uname -m) == arm64 ]] || { echo "Apple Silicon only"; exit 1; }
DEPS=$PWD/Vendor/deps
tools/build-deps.sh
# SwiftPM finds Aravis through pkg-config files; its search path starts with PKG_CONFIG_PATH, so our build comes
# before Homebrew's (SwiftPM ignores PKG_CONFIG_LIBDIR). A change of prefix since the last build needs a clean
# build, because SwiftPM does not notice it.
export PKG_CONFIG_PATH=$DEPS/lib/pkgconfig:$DEPS/sdk-pkgconfig
if [[ "$(cat .build/deps-prefix 2>/dev/null)" != "$DEPS" ]]; then rm -rf .build; fi
mkdir -p .build; echo "$DEPS" > .build/deps-prefix
swift build -c release --arch arm64 --product Astrocam
swift build -c release --arch arm64 --product astrocheck
BINDIR="$(swift build -c release --arch arm64 --product Astrocam --show-bin-path)"
APP=build/Astrocam.app
FW="$APP/Contents/Frameworks"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$FW"
cp "$BINDIR/Astrocam" "$APP/Contents/MacOS/Astrocam"
EXE="$APP/Contents/MacOS/Astrocam"
# The development rpath into Vendor/ has no place in the bundle.
install_name_tool -delete_rpath "$PWD/Vendor/lib" "$EXE" 2>/dev/null || true

# --- Libraries -------------------------------------------------------------------------------------------------
# Walk the load commands of the program and of the Atik and ZWO libraries. Each dependency that is not part of macOS is copied
# to Contents/Frameworks under its own file name, given the install name @rpath/NAME, and the load command that
# named it is rewritten the same way. The walk repeats on each copy, so the whole tree arrives. Atik's libusb and
# the rebuilt one are both libusb-1.0.0.dylib with compatibility version 7.0.0; the app carries one copy, the rebuilt
# one, and the Atik and ZWO libraries load it through @rpath (ZWO's needs compatibility 5.0.0 or newer, and every
# libusb symbol it imports is in the rebuilt copy). Moravian's libgxccd (minos 11, compatibility 1.0.0 for libusb) loads
# it the same way. The executable links neither ZWO's library nor Moravian's; it opens them with dlopen
# (Sources/CASI, Sources/CMoravian), so they are copied here only to be there.
cp Vendor/lib/libatikcameras.dylib Vendor/lib/libASICamera2.dylib Vendor/lib/libgxccd.dylib "$FW/"
typeset -A done_
queue=("$EXE" "$FW/libatikcameras.dylib" "$FW/libASICamera2.dylib" "$FW/libgxccd.dylib")
resolve() {   # NAME-or-PATH -> real path of a library outside macOS
  local d=$1
  case $d in
    @rpath/libusb-1.0.0.dylib) d=$DEPS/lib/libusb-1.0.0.dylib ;;
    @rpath/*) [[ -f "Vendor/lib/${d#@rpath/}" ]] && d="Vendor/lib/${d#@rpath/}" || d="$FW/${d#@rpath/}" ;;
  esac
  print -r -- ${d:A}
}
while (( ${#queue} )); do
  f=${queue[1]}; queue=("${(@)queue[2,-1]}")
  [[ -n ${done_[$f]} ]] && continue; done_[$f]=1
  for dep in ${(f)"$(otool -L "$f" | tail -n +2 | awk '{print $1}')"}; do
    case $dep in /usr/lib/*|/System/*) continue ;; esac
    [[ $dep == @executable_path/* || $dep == @loader_path/* ]] && continue
    name=${dep:t}
    [[ $dep == @rpath/libatikcameras.dylib || $dep == @rpath/libASICamera2.dylib || $dep == @rpath/libgxccd.dylib || $name == ${f:t} ]] && { [[ $f == "$FW/$name" ]] && continue; }
    if [[ ! -f "$FW/$name" ]]; then
      src=$(resolve "$dep")
      [[ -f $src ]] || { echo "cannot find $dep (needed by $f)"; exit 1; }
      cp "$src" "$FW/$name"; chmod u+w "$FW/$name"
      install_name_tool -id "@rpath/$name" "$FW/$name"
    fi
    [[ $dep == "@rpath/$name" ]] || install_name_tool -change "$dep" "@rpath/$name" "$f"
    queue+=("$FW/$name")
  done
done
# The libraries may carry rpaths of their own; drop any that point into Homebrew or the build tree.
for f in "$EXE" "$FW"/*.dylib; do
  for rp in ${(f)"$(otool -l "$f" | awk '/cmd LC_RPATH/{getline; getline; print $2}')"}; do
    case $rp in /opt/homebrew*|/Users/*|/usr/local*) install_name_tool -delete_rpath "$rp" "$f" ;; esac
  done
done

# --- Icon and Info.plist ---------------------------------------------------------------------------------------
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
cp Vendor/ASICamera2-license.txt Vendor/Moravian-license.txt "$APP/Contents/Resources/"
# The newest macOS version any bundled library was built for sets the minimum. ZWO's library is built for macOS 15
# but is loaded lazily, so it does not raise the minimum: on macOS 14 the app runs without ZWO cameras.
MINOS=14.0
for f in "$EXE" "$FW"/*.dylib; do
  [[ ${f:t} == libASICamera2.dylib ]] && continue
  m=$(vtool -show-build "$f" | awk '/minos/{print $2}' | head -1)
  [[ -n $m ]] && [[ $(printf '%s\n%s\n' "$MINOS" "$m" | sort -V | tail -1) == "$m" ]] && MINOS=$m
done
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PLIST-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>Astrocam</string>
  <key>CFBundleIdentifier</key><string>local.astrocam</string>
  <key>CFBundleName</key><string>Astrocam</string>
  <key>CFBundleDisplayName</key><string>Astrocam</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1</string>
  <key>CFBundleVersion</key><string>$(git rev-list --count HEAD 2>/dev/null || echo 1)</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>$MINOS</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>LSArchitecturePriority</key><array><string>arm64</string></array>
  <key>NSLocalNetworkUsageDescription</key><string>Astrocam looks for GigE Vision cameras on your network, and connects to a camera at an address you give. USB cameras need no network access.</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>FITS image</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>CFBundleTypeExtensions</key><array><string>fits</string><string>fit</string><string>fts</string></array>
  </dict></array>
</dict></plist>
PLIST
sed -i '' 's#PLIST-1.0.dtd#PropertyList-1.0.dtd#' "$APP/Contents/Info.plist"

# --- Check, sign, package --------------------------------------------------------------------------------------
bad=0
for f in "$EXE" "$FW"/*.dylib; do
  if otool -L "$f" | tail -n +2 | grep -E '/opt/homebrew|/usr/local|/Users/|/Cellar/' >/dev/null; then
    echo "outside reference in $f:"; otool -L "$f" | grep -E '/opt/homebrew|/usr/local|/Users/|/Cellar/'; bad=1
  fi
done
for f in "$EXE" "$FW"/*.dylib; do
  [[ ${f:t} == libASICamera2.dylib ]] && continue
  m=$(vtool -show-build "$f" | awk '/minos/{print $2}' | head -1)
  [[ $(printf '%s\n%s\n' 14.0 "$m" | sort -V | tail -1) == 14.0 ]] || { echo "${f:t} needs macOS $m"; bad=1; }
done
(( bad == 0 )) || exit 1
echo "$(ls "$FW" | wc -l | tr -d ' ') libraries in the app; none loads from outside it"
# Inside out: libraries first, then the app.
for f in "$FW"/*.dylib; do codesign --force -s - "$f"; done
codesign --force -s - "$APP"
codesign --verify --deep --strict "$APP"

rm -rf build/dmg build/Astrocam.dmg
mkdir -p build/dmg; cp -R "$APP" build/dmg/; ln -s /Applications build/dmg/Applications
hdiutil create -volname Astrocam -srcfolder build/dmg -ov -format UDZO build/Astrocam.dmg >/dev/null
rm -rf build/dmg
echo "Built $APP and build/Astrocam.dmg ($(du -sh "$APP" | cut -f1) app, $(du -sh build/Astrocam.dmg | cut -f1) disk image)"

if [[ $1 == install ]]; then
  DEST=/Applications
  [[ -w $DEST ]] || { DEST=~/Applications; mkdir -p $DEST; }
  rm -rf "$DEST/Astrocam.app"; ditto "$APP" "$DEST/Astrocam.app"
  echo "Installed $DEST/Astrocam.app"
fi
