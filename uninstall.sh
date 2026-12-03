#!/usr/bin/env bash
# uninstall.sh - remove AltTabClone from /Applications
#
# Usage: ./uninstall.sh [--purge]
#   (no option)  quit the app, remove /Applications/AltTabClone.app, forget the
#                installer receipt, and print how to remove the permissions
#   --purge      also delete the preferences (defaults + plist) and reset the Accessibility
#                and Screen Recording grants (tccutil), automatically
set -euo pipefail

APP_NAME="AltTabClone"
BUNDLE_ID="com.example.alttabclone"
APP="/Applications/$APP_NAME.app"
PREFS="$HOME/Library/Preferences/$BUNDLE_ID.plist"

PURGE=0
case "${1:-}" in
    "")       PURGE=0 ;;
    --purge)  PURGE=1 ;;
    -h|--help)
        echo "Usage: $0 [--purge]"
        exit 0
        ;;
    *)
        echo "Unknown option: $1" >&2
        echo "Usage: $0 [--purge]" >&2
        exit 2
        ;;
esac
if [ "$#" -gt 1 ]; then
    echo "Too many arguments." >&2
    echo "Usage: $0 [--purge]" >&2
    exit 2
fi

echo "[1/4] Quitting $APP_NAME ..."
pkill -x "$APP_NAME" 2>/dev/null || true
sleep 1

echo "[2/4] Removing $APP ..."
if [ -e "$APP" ]; then
    if ! rm -rf "$APP" 2>/dev/null; then
        echo "      needs administrator rights, using sudo ..."
        sudo rm -rf "$APP"
    fi
    echo "      removed"
else
    echo "      not installed in /Applications"
fi
DEV_DIR="$HOME/Applications/AltTabClone-dev"
if [ -e "$DEV_DIR" ]; then
    rm -rf "$DEV_DIR"
    echo "      removed dev build folder $DEV_DIR"
fi

echo "[3/4] Forgetting the installer receipt ($BUNDLE_ID) ..."
if sudo pkgutil --forget "$BUNDLE_ID" >/dev/null 2>&1; then
    echo "      receipt forgotten"
else
    echo "      no installer receipt found"
fi

echo "[4/4] Permissions and preferences ..."
if [ "$PURGE" -eq 1 ]; then
    defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
    if [ -e "$PREFS" ]; then
        rm -f "$PREFS"
        echo "      deleted preferences ($PREFS)"
    else
        echo "      preferences deleted"
    fi
    echo "      Note: \"Open at Login\" entries disappear once the app is removed."
    tccutil reset Accessibility "$BUNDLE_ID" || true
    tccutil reset ScreenCapture "$BUNDLE_ID" || true
    echo "      Accessibility and Screen Recording grants reset"
else
    echo "      Preferences kept. Run with --purge to delete them and reset permissions."
    echo "      To remove the permission entries by hand:"
    echo "        System Settings > Privacy & Security > Accessibility    - select AltTabClone, press minus"
    echo "        System Settings > Privacy & Security > Screen Recording - select AltTabClone, press minus"
    echo "      Or run:"
    echo "        tccutil reset Accessibility $BUNDLE_ID"
    echo "        tccutil reset ScreenCapture $BUNDLE_ID"
fi

echo ""
echo "AltTabClone uninstalled."
