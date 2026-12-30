#!/bin/zsh
# Builds the libraries Astrocam bundles (libusb, gettext's libintl, PCRE2, GLib, Aravis) from source for macOS 14,
# arm64 only, into Vendor/deps. The versions are the ones Homebrew ships; the SHA-256 sums are Homebrew's.
#   tools/build-deps.sh          build what is missing (a library already built at its version is skipped)
#   tools/build-deps.sh clean    remove Vendor/deps and build/deps-src
# Needs Xcode's command line tools, curl, and `brew install meson ninja pkg-config`. Libffi, libiconv, zlib and libxml2
# come from macOS (/usr/lib and the SDK), as they do for Homebrew's GLib.
set -eu
ROOT=${0:A:h:h}
PREFIX=$ROOT/Vendor/deps
SRC=$ROOT/build/deps-src
[[ ${1:-} == clean ]] && { rm -rf "$PREFIX" "$SRC"; exit 0; }
[[ $(uname -m) == arm64 ]] || { echo "Apple Silicon only"; exit 1; }
export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
for t in meson ninja pkg-config curl xz bzip2; do command -v $t >/dev/null || { echo "missing $t (brew install meson ninja pkg-config)"; exit 1; }; done

SDK=$(xcrun --show-sdk-path)
export MACOSX_DEPLOYMENT_TARGET=14.0
FLAGS="-arch arm64 -mmacosx-version-min=14.0 -O2 -isysroot $SDK"
export CFLAGS="$FLAGS -I$PREFIX/include" CXXFLAGS="$FLAGS -I$PREFIX/include" OBJCFLAGS="$FLAGS"
export LDFLAGS="-arch arm64 -mmacosx-version-min=14.0 -L$PREFIX/lib -headerpad_max_install_names"
# The SDK ships no .pc files for the libraries macOS provides, so write them (headers from the SDK, library from /usr/lib).
# pkg-config sees only our prefix and these; nothing from Homebrew.
SYSPC=$PREFIX/sdk-pkgconfig
mkdir -p "$PREFIX/.stamps" "$SRC/dl" "$SYSPC"
syspc() {   # NAME VERSION LIBS CFLAGS
  printf 'Name: %s\nDescription: %s from macOS\nVersion: %s\nLibs: %s\nCflags: %s\n' "$1" "$1" "$2" "$3" "$4" > "$SYSPC/$1.pc"
}
syspc libffi 3.4.6 "-lffi" "-I$SDK/usr/include/ffi"
syspc libxml-2.0 2.9.13 "-lxml2" "-I$SDK/usr/include/libxml2"
syspc zlib 1.2.12 "-lz" ""
export PKG_CONFIG_LIBDIR=$PREFIX/lib/pkgconfig:$SYSPC
unset PKG_CONFIG_PATH
JOBS=$(sysctl -n hw.ncpu)

# fetch NAME VERSION URL SHA256 -> unpacks into a fresh $SRC/NAME-VERSION
fetch() {
  local name=$1 ver=$2 url=$3 sha=$4 tb=$SRC/dl/${3:t}
  [[ -f $tb ]] || { curl -fL --retry 3 -o "$tb.part" "$url" && mv -f "$tb.part" "$tb"; }
  [[ $(shasum -a 256 "$tb" | awk '{print $1}') == $sha ]] || { echo "SHA-256 mismatch for $tb"; rm -f "$tb"; exit 1; }
  rm -rf "$SRC/$name-$ver"; mkdir -p "$SRC/$name-$ver"
  tar -xf "$tb" -C "$SRC/$name-$ver" --strip-components=1
}
# Build output goes to $SRC/NAME.log; the tail is shown if a step fails.
quiet() { local name=$1; shift; echo "building $name"; "$@" > "$SRC/$name.log" 2>&1 || { tail -40 "$SRC/$name.log"; echo "$name failed; see $SRC/$name.log"; exit 1; }; }
# todo NAME VERSION -> true when it still has to be built
todo() { [[ ! -f $PREFIX/.stamps/$1-$2 ]]; }
done_() { touch "$PREFIX/.stamps/$1-$2"; echo "built $1 $2"; }

MESON_COMMON=(--prefix "$PREFIX" --libdir lib --buildtype release --default-library shared --wrap-mode nodownload)
autotools() {   # DIR [configure options]: configure, make, make install
  local dir=$1; shift
  cd "$dir" && ./configure --prefix="$PREFIX" --disable-static --enable-shared --disable-dependency-tracking "$@" && make -j$JOBS && make install
}
mesonbuild() {  # DIR [meson options]
  local dir=$1; shift
  meson setup "$dir-build" "$dir" $MESON_COMMON "$@" && meson compile -C "$dir-build" && meson install -C "$dir-build"
}

V=1.0.30
if todo libusb $V; then
  fetch libusb $V https://github.com/libusb/libusb/releases/download/v$V/libusb-$V.tar.bz2 fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
  quiet libusb autotools "$SRC/libusb-$V"
  done_ libusb $V
fi

# gettext 1.0: only libintl, from gettext-runtime. configure runs in gettext-runtime, make in its intl directory.
gettext_intl() {
  local d=$SRC/gettext-1.0/gettext-runtime
  cd "$d" && ./configure --prefix="$PREFIX" --disable-static --enable-shared --disable-dependency-tracking \
      --disable-java --disable-csharp --without-emacs --with-libiconv-prefix=/usr \
  && make -C intl -j$JOBS && make -C intl install
}
V=1.0
if todo gettext $V; then
  fetch gettext $V https://ftpmirror.gnu.org/gettext/gettext-$V.tar.gz 85d99b79c981a404874c02e0342176cf75c7698e2b51fe41031cf6526d974f1a
  quiet gettext gettext_intl
  done_ gettext $V
fi

V=10.50
if todo pcre2 $V; then
  fetch pcre2 $V https://github.com/PCRE2Project/pcre2/releases/download/pcre2-$V/pcre2-$V.tar.bz2 7fab184d17d8f24f52deb4eb3782af7484541913cbc75295c5d292b1cf9e1a1d
  quiet pcre2 autotools "$SRC/pcre2-$V" --enable-pcre2-16 --enable-pcre2-32 --enable-jit=auto
  done_ pcre2 $V
fi

V=2.90.3
if todo glib $V; then
  fetch glib $V https://download.gnome.org/sources/glib/2.90/glib-$V.tar.xz 03210c169b2e5f122fd7e12070c7423f4fbf9139cecdeb9c6a11ef4d46773574
  quiet glib mesonbuild "$SRC/glib-$V" -Dtests=false -Dintrospection=disabled -Ddocumentation=false -Dman-pages=disabled \
      -Dsysprof=disabled -Dlibmount=disabled -Dselinux=disabled -Dxattr=false -Dnls=enabled -Dglib_debug=disabled -Dlibelf=disabled
  done_ glib $V
fi

V=0.8.37
if todo aravis $V; then
  fetch aravis $V https://github.com/AravisProject/aravis/releases/download/$V/aravis-$V.tar.xz 231d22a63d3f8bcd0aa7868c05210b6ab532ea73a04c969fa8c9c643eff9a60c
  quiet aravis mesonbuild "$SRC/aravis-$V" -Dviewer=disabled -Dgst-plugin=disabled -Dtests=false -Ddocumentation=disabled \
      -Dintrospection=disabled -Dusb=enabled -Dpacket-socket=disabled
  done_ aravis $V
fi
echo "deps ready in $PREFIX"
