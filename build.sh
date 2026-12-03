#!/usr/bin/env bash
# build.sh - AltTabClone build (Apple Silicon arm64, macOS 14 minimum)
#
# Compiles every Sources/*.swift file, signs the bundle with the stable local
# identity (sign-lib.sh), runs the binary's --selftest and --version checks,
# then installs the .app to $HOME/Applications/AltTabClone-dev/AltTabClone.app,
# or to $ALTTAB_APP_OUT. The install is atomic: the bundle is copied to
# "<out>.new", verified, and only then moved over the old one.
#
# Everything is built in a local temp dir, and the default output is outside the
# script folder: that folder lives in iCloud Drive, whose xattrs break code
# signatures.
#
# Env overrides:
#   ALTTAB_APP_OUT=/full/path/AltTabClone.app   where to write the finished bundle
#   ALTTAB_TYPECHECK=1                          swiftc -typecheck only, then exit
set -euo pipefail
shopt -s nullglob

APP_NAME="AltTabClone"
BUNDLE_ID="com.example.alttabclone"

# Apple Silicon only, macOS 14 minimum
TARGET="arm64-apple-macos14.0"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION_FILE="$SCRIPT_DIR/VERSION"
SRC_DIR="$SCRIPT_DIR/Sources"
APP_OUT="${ALTTAB_APP_OUT:-$HOME/Applications/AltTabClone-dev/$APP_NAME.app}"

# ── Version ──────────────────────────────────────────────────────
if [ ! -f "$VERSION_FILE" ]; then
    echo "ERROR: VERSION file not found: $VERSION_FILE" >&2
    exit 1
fi
VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
if [ -z "$VERSION" ]; then
    echo "ERROR: VERSION file is empty: $VERSION_FILE" >&2
    exit 1
fi

# ── Sources ──────────────────────────────────────────────────────
if [ ! -d "$SRC_DIR" ]; then
    echo "ERROR: Sources folder not found: $SRC_DIR" >&2
    exit 1
fi
SOURCES=("$SRC_DIR"/*.swift)
if [ "${#SOURCES[@]}" -eq 0 ]; then
    echo "ERROR: no .swift files in $SRC_DIR" >&2
    exit 1
fi

SDK="$(xcrun --show-sdk-path --sdk macosx)"

# Flags shared by the typecheck and the real build (-O is added for the build only)
SWIFT_FLAGS=(
    -whole-module-optimization
    -swift-version 5
    -sdk "$SDK"
    -target "$TARGET"
    -module-name "$APP_NAME"
    -framework Cocoa
    -framework SwiftUI
    -framework ServiceManagement
    -framework ApplicationServices
    -framework ScreenCaptureKit
    -F /System/Library/PrivateFrameworks
    -framework SkyLight
)

# ── Typecheck-only mode ──────────────────────────────────────────
if [ "${ALTTAB_TYPECHECK:-0}" = "1" ]; then
    echo "Typecheck: ${#SOURCES[@]} file(s), target $TARGET, version $VERSION"
    swiftc -typecheck "${SWIFT_FLAGS[@]}" "${SOURCES[@]}"
    echo "Typecheck OK"
    exit 0
fi

# ── Local build workspace (never inside the iCloud script folder) ─
WORK="$(mktemp -d /tmp/alttab-build.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

APP_BUNDLE="$WORK/$APP_NAME.app"
MACOS_DIR="$APP_BUNDLE/Contents/MacOS"
RES_DIR="$APP_BUNDLE/Contents/Resources"
BINARY="$MACOS_DIR/$APP_NAME"
PLIST="$APP_BUNDLE/Contents/Info.plist"
ENTITLEMENTS="$WORK/$APP_NAME.entitlements"

echo "[1/6] Preparing bundle in $WORK ..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RES_DIR"

echo "[2/6] Writing Info.plist (version $VERSION) ..."
cat > "$PLIST" << PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
    "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>AltTabClone</string>
    <key>CFBundleDisplayName</key>       <string>AltTabClone</string>
    <key>CFBundleIdentifier</key>        <string>com.example.alttabclone</string>
    <key>CFBundleVersion</key>           <string>$VERSION</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleExecutable</key>        <string>AltTabClone</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>NSPrincipalClass</key>          <string>NSApplication</string>
    <key>LSMinimumSystemVersion</key>    <string>14.0</string>
    <key>LSUIElement</key>               <true/>
    <key>NSAccessibilityUsageDescription</key>
    <string>AltTabClone intercepts Option+Tab globally to show the window switcher.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>AltTabClone captures live window thumbnails for the switcher.</string>
    <key>NSRequiresAquaSystemAppearance</key>  <false/>
    <key>NSSupportsAutomaticTermination</key>  <false/>
</dict>
</plist>
PLIST_EOF

echo "[3/6] Compiling ${#SOURCES[@]} source file(s) (arm64, macOS 14, -O) ..."
swiftc -O "${SWIFT_FLAGS[@]}" -o "$BINARY" "${SOURCES[@]}"
echo "      Compiled OK  ($(du -sh "$BINARY" | cut -f1))"

echo "[4/6] Signing ..."
cat > "$ENTITLEMENTS" << 'ENT_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
    "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.automation.apple-events</key><true/>
</dict>
</plist>
ENT_EOF

# shellcheck source=sign-lib.sh
source "$SCRIPT_DIR/sign-lib.sh"
MODE="$(codesign_stable "$APP_BUNDLE" "$ENTITLEMENTS")"
if [ "$MODE" = "stable" ]; then
    echo "      Signed with stable identity ($SIGN_ID) - TCC grants persist across updates"
else
    echo "      Signed ad-hoc (stable identity unavailable - grants reset each update)"
fi

echo "[5/6] Self-test and version check ..."
if ! "$BINARY" --selftest; then
    echo "ERROR: --selftest failed; bundle not installed." >&2
    exit 1
fi
if ! REPORTED="$("$BINARY" --version)"; then
    echo "ERROR: --version failed; bundle not installed." >&2
    exit 1
fi
REPORTED="$(printf '%s' "$REPORTED" | tr -d '[:space:]')"
if [ "$REPORTED" != "$VERSION" ]; then
    echo "ERROR: --version printed '$REPORTED', expected '$VERSION'; bundle not installed." >&2
    exit 1
fi
echo "      selftest passed, --version = $REPORTED"

echo "[6/6] Installing to $APP_OUT ..."
mkdir -p "$(dirname "$APP_OUT")"
APP_NEW="$APP_OUT.new"
rm -rf "$APP_NEW"
ditto "$APP_BUNDLE" "$APP_NEW"
xattr -cr "$APP_NEW"
if ! codesign -v --strict "$APP_NEW"; then
    echo "ERROR: installed copy fails codesign verification; previous app left untouched." >&2
    rm -rf "$APP_NEW"
    exit 1
fi
rm -rf "$APP_OUT"
mv "$APP_NEW" "$APP_OUT"

echo ""
echo "============================================================"
echo "  AltTabClone v$VERSION - build complete"
echo "============================================================"
echo ""
echo "  App:     $APP_OUT"
echo "  Launch:  open '$APP_OUT'"
echo ""
echo "  Permissions required (grant both, then relaunch):"
echo "  1) System Settings > Privacy & Security > Accessibility    - add and turn ON"
echo "  2) System Settings > Privacy & Security > Screen Recording - add and turn ON"
echo ""
