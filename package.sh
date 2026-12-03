#!/usr/bin/env bash
# package.sh - AltTabClone installer builder
#
# Output (single file): dist/AltTabClone-<version>.pkg
#   Double-click installer. Always installs to /Applications/AltTabClone.app and
#   allows reinstalling the same version.
#
# Requires: Apple Silicon Mac, macOS 14+
set -euo pipefail
shopt -s nullglob

APP_NAME="AltTabClone"
BUNDLE_ID="com.example.alttabclone"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION_FILE="$SCRIPT_DIR/VERSION"
if [ ! -f "$VERSION_FILE" ]; then
    echo "ERROR: VERSION file not found: $VERSION_FILE" >&2
    exit 1
fi
VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
if [ -z "$VERSION" ]; then
    echo "ERROR: VERSION file is empty: $VERSION_FILE" >&2
    exit 1
fi

DIST="${ALTTAB_DIST:-$SCRIPT_DIR/dist}"
FINAL_PKG="$DIST/${APP_NAME}-${VERSION}.pkg"

# Everything is assembled in a LOCAL temp dir, never in iCloud Drive (its
# per-file xattrs break code signatures). Only the sealed .pkg is copied to dist/.
WORK="$(mktemp -d /tmp/alttab-pkg.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

BUILT_APP="$WORK/build/$APP_NAME.app"
ROOT_DIR="$WORK/root"                  # contains only AltTabClone.app
PKG_SCRIPTS="$WORK/scripts"
PKG_RES="$WORK/resources"
PKG_WORK="$WORK/pkg"                   # component.pkg + Distribution.xml
COMPONENT_PKG="$PKG_WORK/component.pkg"
BUILD_PKG="$WORK/${APP_NAME}-${VERSION}.pkg"   # built here, moved to dist/ only after verification
COMPONENT_PLIST="$WORK/component.plist"
DIST_XML="$PKG_WORK/Distribution.xml"

echo ""
echo "============================================================"
echo "  AltTabClone v$VERSION - installer builder"
echo "============================================================"
echo ""

# ── 1: Build (into local temp, via build.sh) ─────────────────────
echo "[1/5] Building (via build.sh) ..."
mkdir -p "$WORK/build"
ALTTAB_APP_OUT="$BUILT_APP" bash "$SCRIPT_DIR/build.sh"

# ── 2: Stage the app alone in a root dir and verify it strictly ───
echo "[2/5] Staging and verifying the app ..."
mkdir -p "$ROOT_DIR" "$PKG_SCRIPTS" "$PKG_RES" "$PKG_WORK"
ditto "$BUILT_APP" "$ROOT_DIR/$APP_NAME.app"
# Must verify strictly, or the shipped app would read as "damaged".
if codesign -v --deep --strict "$ROOT_DIR/$APP_NAME.app" 2>/dev/null; then
    echo "      signature verifies clean"
else
    echo "ERROR: staged app fails strict codesign verification" >&2
    codesign -v --deep --strict "$ROOT_DIR/$APP_NAME.app"
    exit 1
fi

# ── 3: Installer scripts, resources, component plist, distribution ─
echo "[3/5] Building PKG installer ..."

# preinstall: quit a running copy so the bundle is not replaced under a live
# process. User-context commands run as the console user, not root. Waits up
# to 5 s for the process to go, then force-kills. Never fails the install.
cat > "$PKG_SCRIPTS/preinstall" << 'PRE_EOF'
#!/bin/bash
CONSOLE_UID=$(/usr/bin/stat -f %u /dev/console 2>/dev/null || echo 0)
run_user() {
    if [ "$CONSOLE_UID" != "0" ]; then
        /bin/launchctl asuser "$CONSOLE_UID" /usr/bin/sudo -u "#$CONSOLE_UID" "$@"
    else
        "$@"
    fi
}
run_user /usr/bin/pkill -x AltTabClone >/dev/null 2>&1 || true
i=0
while [ "$i" -lt 25 ] && /usr/bin/pgrep -x AltTabClone >/dev/null 2>&1; do
    /bin/sleep 0.2
    i=$((i + 1))
done
if /usr/bin/pgrep -x AltTabClone >/dev/null 2>&1; then
    run_user /usr/bin/pkill -9 -x AltTabClone >/dev/null 2>&1 || true
fi
exit 0
PRE_EOF

# postinstall: strip quarantine, make sure no old instance is alive (the new app
# exits immediately if it finds another running instance), then relaunch as the
# logged-in user. Never fails the install.
cat > "$PKG_SCRIPTS/postinstall" << 'POST_EOF'
#!/bin/bash
APP="/Applications/AltTabClone.app"
/usr/bin/xattr -dr com.apple.quarantine "$APP" >/dev/null 2>&1 || true

# Resolve the console (GUI) user so we act on their session, not root's.
CONSOLE_UID=$(/usr/bin/stat -f %u /dev/console 2>/dev/null || echo 0)
run_user() {
    if [ "$CONSOLE_UID" != "0" ]; then
        /bin/launchctl asuser "$CONSOLE_UID" /usr/bin/sudo -u "#$CONSOLE_UID" "$@"
    else
        "$@"
    fi
}
run_user /usr/bin/pkill -x AltTabClone >/dev/null 2>&1 || true
i=0
while [ "$i" -lt 25 ] && /usr/bin/pgrep -x AltTabClone >/dev/null 2>&1; do
    /bin/sleep 0.2
    i=$((i + 1))
done
if /usr/bin/pgrep -x AltTabClone >/dev/null 2>&1; then
    run_user /usr/bin/pkill -9 -x AltTabClone >/dev/null 2>&1 || true
    /bin/sleep 0.5
fi
run_user /usr/bin/open "$APP" >/dev/null 2>&1 || true
exit 0
POST_EOF
chmod +x "$PKG_SCRIPTS/preinstall" "$PKG_SCRIPTS/postinstall"

# Component plist: install to /Applications exactly, never relocate to a
# previously seen bundle, and never refuse a reinstall of the same version.
cat > "$COMPONENT_PLIST" << 'COMP_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
    "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
    <dict>
        <key>BundleIsRelocatable</key>    <false/>
        <key>BundleIsVersionChecked</key> <false/>
        <key>RootRelativeBundlePath</key> <string>AltTabClone.app</string>
    </dict>
</array>
</plist>
COMP_EOF

cat > "$PKG_RES/welcome.html" << 'HTML_EOF'
<!DOCTYPE html><html><head><meta charset="UTF-8">
<style>
  :root { color-scheme: light dark; }
  body { font-family:-apple-system,sans-serif; font-size:13px; color:#1d1d1f; background:#ffffff; padding:18px 22px; }
  h2   { font-size:17px; margin:0 0 4px 0; }
  .sub { color:#6e6e73; margin-bottom:14px; }
  .box { background:#f5f5f7; border-radius:8px; padding:10px 13px; margin:7px 0; }
  .note { background:#fff4d6; color:#5c4300; border-radius:8px; padding:10px 13px; margin:12px 0; }
  kbd  { font-family:monospace; background:#e8e8ed; padding:1px 5px; border-radius:4px; }
  ul   { margin:4px 0 0 18px; padding:0; }
  li   { margin:3px 0; }
  @media (prefers-color-scheme: dark) {
    body  { color:#f5f5f7; background:#1e1e20; }
    .sub  { color:#a1a1a6; }
    .box  { background:#2c2c2e; }
    .note { background:#3d3520; color:#ffe9a8; }
    kbd   { background:#3a3a3c; color:#f5f5f7; }
  }
</style></head><body>
<h2>AltTabClone @VERSION@</h2>
<p class="sub">Window switcher for macOS. Requires macOS 14 (Sonoma) or later on Apple Silicon.</p>

<p><strong>What is new</strong></p>
<div class="box">
  <ul>
    <li><kbd>Option+Tab</kbd> switches between all windows.</li>
    <li><kbd>Option+`</kbd> switches between the windows of the current app.</li>
    <li>Windows are listed in most-recently-used order.</li>
    <li>While the switcher is open: <kbd>W</kbd> close, <kbd>M</kbd> minimize,
        <kbd>H</kbd> hide, <kbd>Q</kbd> quit, <kbd>F</kbd> fullscreen,
        <kbd>S</kbd> search, arrow keys to move, <kbd>Esc</kbd> to dismiss.</li>
    <li>Settings window: click the menu-bar icon, then Settings.</li>
    <li>Three appearance styles to choose from in Settings.</li>
    <li>Lower idle CPU use.</li>
  </ul>
</div>

<p><strong>Permissions</strong></p>
<div class="box">
  <strong>Accessibility</strong> (required) for the shortcuts. Click the menu-bar icon,
  choose "Enable Accessibility", and turn AltTabClone ON.
</div>
<div class="box">
  <strong>Screen Recording</strong> (optional) for live window thumbnails. Choose
  "Enable Screen Recording" from the same menu.
</div>

<div class="note">
  This build is signed with a new local certificate. If you are updating from 8.x,
  macOS will ask for Accessibility and Screen Recording once more. If AltTabClone is
  already listed there, remove it with the minus button and add it again.
</div>
</body></html>
HTML_EOF

cat > "$PKG_RES/conclusion.html" << 'HTML_EOF'
<!DOCTYPE html><html><head><meta charset="UTF-8">
<style>
  :root { color-scheme: light dark; }
  body { font-family:-apple-system,sans-serif; font-size:13px; color:#1d1d1f; background:#ffffff; padding:18px 22px; }
  h2   { color:#147d3d; font-size:17px; margin:0 0 8px 0; }
  .box { background:#f5f5f7; border-radius:8px; padding:10px 13px; margin:7px 0; }
  .note { background:#fff4d6; color:#5c4300; border-radius:8px; padding:10px 13px; margin:12px 0; }
  kbd  { font-family:monospace; background:#e8e8ed; padding:1px 5px; border-radius:4px; }
  @media (prefers-color-scheme: dark) {
    body  { color:#f5f5f7; background:#1e1e20; }
    h2    { color:#4cd17a; }
    .box  { background:#2c2c2e; }
    .note { background:#3d3520; color:#ffe9a8; }
    kbd   { background:#3a3a3c; color:#f5f5f7; }
  }
</style></head><body>
<h2>AltTabClone @VERSION@ is installed</h2>
<p>The app has launched. Look for the window-switcher icon in the menu bar.
Finish setup from that menu:</p>
<div class="box">
  <strong>Enable Accessibility</strong> (required for the shortcuts).
  Turn AltTabClone ON. The shortcuts start working within about two seconds.
</div>
<div class="box">
  <strong>Enable Screen Recording</strong> (optional) for live window thumbnails.
</div>

<div class="note">
  This build is signed with a new local certificate. If you are updating from 8.x,
  macOS will ask for Accessibility and Screen Recording once more. If AltTabClone is
  already listed there, remove it with the minus button and add it again.
</div>
</body></html>
HTML_EOF

# Fill the version into the HTML pages (placeholders are written with a quoted heredoc).
for page in "$PKG_RES/welcome.html" "$PKG_RES/conclusion.html"; do
    sed "s|@VERSION@|$VERSION|g" "$page" > "$page.tmp"
    mv "$page.tmp" "$page"
done

cat > "$DIST_XML" << DIST_EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="1">
    <title>AltTabClone $VERSION</title>
    <welcome    file="welcome.html"    mime-type="text/html"/>
    <conclusion file="conclusion.html" mime-type="text/html"/>
    <options customize="never" require-scripts="false" rootVolumeOnly="false" hostArchitectures="arm64"/>
    <allowed-os-versions><os-version min="14.0"/></allowed-os-versions>
    <pkg-ref id="$BUNDLE_ID"/>
    <choices-outline>
        <line choice="default"><line choice="$BUNDLE_ID"/></line>
    </choices-outline>
    <choice id="default"/>
    <choice id="$BUNDLE_ID" visible="false"><pkg-ref id="$BUNDLE_ID"/></choice>
    <pkg-ref id="$BUNDLE_ID" version="$VERSION" onConclusion="none">component.pkg</pkg-ref>
</installer-gui-script>
DIST_EOF

pkgbuild \
    --root             "$ROOT_DIR" \
    --component-plist  "$COMPONENT_PLIST" \
    --install-location /Applications \
    --scripts          "$PKG_SCRIPTS" \
    --identifier       "$BUNDLE_ID" \
    --version          "$VERSION" \
    "$COMPONENT_PKG"

productbuild \
    --distribution "$DIST_XML" \
    --package-path "$PKG_WORK" \
    --resources    "$PKG_RES" \
    "$BUILD_PKG"

# ── 4: Verify the finished package ───────────────────────────────
echo "[4/5] Verifying the package ..."

echo "      pkgutil --check-signature (informational):"
pkgutil --check-signature "$BUILD_PKG" || echo "      (package is not signed - informational only)"

# A distribution (product) archive may not list files via --payload-files, so
# expand it and inspect the component package's Bom instead.
EXPANDED="$WORK/expanded"
pkgutil --expand "$BUILD_PKG" "$EXPANDED"
PAYLOAD_OK=0
for bom in "$EXPANDED"/*.pkg/Bom; do
    [ -e "$bom" ] || continue
    [ -e "$(dirname "$bom")/Payload" ] || continue
    BOM_LIST="$(lsbom -s "$bom" 2>/dev/null || true)"
    if grep -q 'AltTabClone.app/Contents/MacOS/AltTabClone' <<< "$BOM_LIST"; then
        PAYLOAD_OK=1
        break
    fi
done
if [ "$PAYLOAD_OK" -ne 1 ]; then
    # Fallback for flat layouts
    PAYLOAD="$(pkgutil --payload-files "$BUILD_PKG" 2>/dev/null || true)"
    if grep -Eq '(^|/)AltTabClone\.app/Contents/MacOS/AltTabClone$' <<< "$PAYLOAD"; then
        PAYLOAD_OK=1
    fi
fi
if [ "$PAYLOAD_OK" -ne 1 ]; then
    echo "ERROR: AltTabClone.app/Contents/MacOS/AltTabClone is missing from the package payload; dist/ left untouched" >&2
    exit 1
fi
echo "      payload contains AltTabClone.app/Contents/MacOS/AltTabClone"

# Verified: now replace older installers in dist/ and move the new one in.
mkdir -p "$DIST"
for old in "$DIST/${APP_NAME}"*.pkg "$DIST/${APP_NAME}"*.dmg; do
    if [ -e "$old" ]; then
        rm -f "$old"
    fi
done
mv "$BUILD_PKG" "$FINAL_PKG"

echo "      size:    $(du -h "$FINAL_PKG" | cut -f1)  ($(wc -c < "$FINAL_PKG" | tr -d ' ') bytes)"
echo "      SHA-256: $(shasum -a 256 "$FINAL_PKG" | awk '{print $1}')"

# Signing mode of the packaged app, from its designated requirement.
DR_FULL="$(codesign -d -r- "$ROOT_DIR/$APP_NAME.app" 2>&1 || true)"
DR_LINE="$(printf '%s\n' "$DR_FULL" | grep 'designated =>' || true)"
if printf '%s' "$DR_LINE" | grep -q 'certificate leaf' && ! printf '%s' "$DR_LINE" | grep -q 'cdhash'; then
    SIGN_MODE="stable"
else
    SIGN_MODE="adhoc"
fi

# ── 5: Summary ───────────────────────────────────────────────────
echo "[5/5] Done."
echo ""
echo "============================================================"
echo "  Installer: $FINAL_PKG"
echo "============================================================"
echo ""
echo "  SIGNING MODE: $SIGN_MODE"
if [ "$SIGN_MODE" = "adhoc" ]; then
    echo "  (ad-hoc: macOS privacy grants reset on every update)"
fi
echo "  $DR_LINE"
echo ""
echo "  Install: double-click the .pkg and follow the prompts."
echo "  If Gatekeeper blocks it: right-click the .pkg > Open, or"
echo "  System Settings > Privacy & Security > Open Anyway."
echo ""
