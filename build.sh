#!/bin/sh
# EFI Mounter - builds the app on THIS Mac from the source files next to this script,
# then installs it to ~/Applications/EFI Mounter.app
#
# Run it from Terminal:   sh build.sh
#
# To make a copy for OTHER people (Intel and Apple silicon in one app), run:   sh build.sh --release
# That builds the app and puts a zip on your Desktop. It does not install anything.
#
# Needs: macOS 12 or newer, the Xcode Command Line Tools (for the Swift compiler), and Python 3 to mount.
# Builds in a temporary folder first; nothing is installed unless everything works.
# If EFI Mounter is already installed, it is MOVED (not deleted) to
#   ~/EFI Mounter previous <date and time>.app
# Undo: delete ~/Applications/EFI Mounter.app and move that saved copy back.
# It does not touch any disk, EFI partition or system file.

set -e

MODE="${1:-install}"
VERSION=22

HERE=$(cd "$(dirname "$0")" && pwd)
SRC="$HERE/EFIMounter.swift"
EFI="$HERE/efimount"
ICON="$HERE/EFIMounterIcon.icns"
DEST="$HOME/Applications/EFI Mounter.app"
OLD27="$HOME/Applications/EFI Mounter 27.app"
STAMP=$(date +%Y%m%d-%H%M%S)
EXPECT="9c88330172caf6d2eb629182d9d407dc4b35bec35addf6609adbe25df8d52330"

RELEASE_ZIP="$HOME/Desktop/EFI-Mounter-$VERSION-for-Intel-and-Apple-silicon.zip"
if [ "$MODE" = "--release" ] && [ -e "$RELEASE_ZIP" ]; then
  echo "$RELEASE_ZIP already exists. Move it away first, then run this again."
  exit 1
fi
if [ ! -f "$SRC" ]; then echo "Missing $SRC"; exit 1; fi
if [ ! -f "$EFI" ]; then echo "Missing $EFI"; exit 1; fi

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "The Swift compiler was not found."
  echo "Install Apple's Command Line Tools with this command, wait for it to finish, then run build.sh again:"
  echo "  xcode-select --install"
  exit 1
fi

GOT=$(shasum -a 256 "$EFI" | awk '{print $1}')
if [ "$GOT" != "$EXPECT" ]; then
  echo "The efimount helper does not match the version that was tested."
  echo "  expected $EXPECT"
  echo "  found    $GOT"
  exit 1
fi

BUILD=$(mktemp -d "${TMPDIR:-/tmp}/efimounter.XXXXXX")
APP="$BUILD/EFI Mounter.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$SRC" "$BUILD/main.swift"

echo "--- compiling (Apple silicon and Intel) ---"
ARCHS=""
for A in arm64 x86_64; do
  if xcrun swiftc -swift-version 5 -O -target "$A-apple-macosx12.0" \
       -o "$BUILD/EFIMounter-$A" "$BUILD/main.swift" 2>"$BUILD/errors-$A.txt"; then
    ARCHS="$ARCHS $A"
    echo "built for $A"
  else
    echo "could not build for $A"
  fi
done
if [ -z "$ARCHS" ]; then
  echo "Compiling failed. The compiler said:"
  cat "$BUILD/errors-x86_64.txt"
  exit 1
fi
# shellcheck disable=SC2086
set -- $ARCHS
if [ $# -eq 2 ]; then
  lipo -create -output "$APP/Contents/MacOS/EFIMounter" "$BUILD/EFIMounter-arm64" "$BUILD/EFIMounter-x86_64"
else
  cp "$BUILD/EFIMounter-$1" "$APP/Contents/MacOS/EFIMounter"
fi
chmod 755 "$APP/Contents/MacOS/EFIMounter"

cp "$EFI" "$APP/Contents/Resources/efimount"
chmod 755 "$APP/Contents/Resources/efimount"

echo "--- app icon ---"
ICON_OK=no
if [ -f "$ICON" ] && [ "$(head -c 4 "$ICON")" = "icns" ]; then
  cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
  ICON_OK=yes
  echo "using the supplied icon"
else
  echo "no icon file found; drawing a plain one"
  if "$APP/Contents/MacOS/EFIMounter" --make-icons "$BUILD/AppIcon.iconset" \
     && iconutil -c icns "$BUILD/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"; then
    ICON_OK=yes
  fi
fi

{
cat <<'PLIST1'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>EFI Mounter</string>
  <key>CFBundleDisplayName</key><string>EFI Mounter</string>
  <key>CFBundleIdentifier</key><string>local.efimounter27</string>
  <key>CFBundleExecutable</key><string>EFIMounter</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>22</string>
  <key>CFBundleShortVersionString</key><string>22.0</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>EFI Mounter opens a mounted EFI partition in a new Finder window.</string>
PLIST1
if [ "$ICON_OK" = "yes" ]; then
  echo '  <key>CFBundleIconFile</key><string>AppIcon</string>'
fi
cat <<'PLIST2'
</dict>
</plist>
PLIST2
} > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist"

echo "--- signing (ad hoc, for this Mac only) ---"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP" && echo "signature ok"

if [ "$MODE" = "--release" ]; then
  echo "--- packaging for other people ---"
  STAGE="$BUILD/stage/EFI Mounter"
  mkdir -p "$STAGE"
  mv "$APP" "$STAGE/EFI Mounter.app"
  cp "$HERE/READ-ME-FIRST.txt" "$STAGE/READ ME FIRST.txt"
  (cd "$BUILD/stage" && ditto -c -k --keepParent "EFI Mounter" "$RELEASE_ZIP")
  chmod -R u+w "$BUILD"; rm -rf "$BUILD"
  echo "Made: $RELEASE_ZIP"
  shasum -a 256 "$RELEASE_ZIP"
  echo "Architectures in the app:$ARCHS"
  exit 0
fi

echo "--- installing ---"
mkdir -p "$HOME/Applications"
if [ -e "$OLD27" ]; then
  pkill -x EFIMounter27 || true
  sleep 1
  mv "$OLD27" "$HOME/EFI Mounter 27 previous $STAMP.app"
  echo "Old EFI Mounter 27 moved to: $HOME/EFI Mounter 27 previous $STAMP.app"
fi
if [ -e "$DEST" ]; then
  pkill -x EFIMounter || true
  sleep 1
  mv "$DEST" "$HOME/EFI Mounter previous $STAMP.app"
  echo "Old version moved to: $HOME/EFI Mounter previous $STAMP.app"
fi
mv "$APP" "$DEST"
chmod -R u+w "$BUILD"; rm -rf "$BUILD"
echo "Built: $DEST"
echo "Open it with:  open \"$DEST\""
