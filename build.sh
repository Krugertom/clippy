#!/bin/bash
# Builds Clippy.app into ./build.
#   ./build.sh           build only
#   ./build.sh run       build + relaunch from ./build
#   ./build.sh install   build + install to /Applications + launch
#   ./build.sh test      build + run the self-test (private pasteboard, temp data)
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP=build/Clippy.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Clippy "$APP/Contents/MacOS/Clippy"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# --- Signing -----------------------------------------------------------------
# macOS ties privacy grants (Accessibility, for paste-on-click) to the app's
# code-signing *designated requirement*. A plain ad-hoc signature's requirement
# is the hash of that exact binary, so every rebuild looked like a brand-new app
# and macOS asked for permission again (while Settings still showed the stale
# entry switched on). Pinning the requirement to the bundle identifier keeps the
# app's identity stable across rebuilds: grant once, keep it.
#
# Have a real certificate? `CLIPPY_SIGN_IDENTITY="Apple Development: …" ./build.sh`
BUNDLE_ID=com.tomkruger.clippy
STABLE_REQ="designated => identifier \"$BUNDLE_ID\""
if [[ -n "${CLIPPY_SIGN_IDENTITY:-}" ]]; then
  codesign --force -s "$CLIPPY_SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP"
else
  codesign --force -s - --identifier "$BUNDLE_ID" -r="$STABLE_REQ" "$APP" 2>/dev/null
fi
codesign --verify --strict "$APP"

echo "Built $APP"

case "${1:-}" in
  test)
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT
    CLIPPY_DATA_DIR="$TMP" .build/release/Clippy --selftest
    ;;
  run)
    pkill -x Clippy 2>/dev/null || true
    sleep 0.3
    open "$APP"
    echo "Clippy is running — press your shortcut (⌘1 by default) to open the bar."
    ;;
  install)
    # Coming from a build signed the old way? Its Accessibility entry is pinned
    # to a binary that no longer exists and can never match again — clear that
    # one stale entry so macOS shows a single fresh, working switch.
    if [[ -d /Applications/Clippy.app ]] &&
       codesign -d -r- /Applications/Clippy.app 2>&1 | grep -q 'designated => cdhash'; then
      tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
      echo "Cleared Clippy's stale Accessibility entry — enable it once more via the \"Enable Paste\" pill."
    fi
    pkill -x Clippy 2>/dev/null || true
    sleep 0.3
    rm -rf /Applications/Clippy.app
    cp -R "$APP" /Applications/Clippy.app
    open /Applications/Clippy.app
    echo "Installed to /Applications/Clippy.app and launched — press your shortcut (⌘1 by default)."
    ;;
esac
