#!/usr/bin/env bash
# Build TFA.app (a double-clickable macOS bundle) from the SwiftPM executable.
#
# Usage:  scripts/build-app.sh [debug|release]   (default: release)
# Output: ./TFA.app
#
# The SwiftPM target/binary is still named "Mux" (so Package.swift keeps working); only the
# user-facing app bundle is "TFA" (Terminal For AI). Hence the two separate names below:
# BIN_NAME locates the built binary, APP_NAME names the bundle.
#
# For day-to-day development you can just run `swift run Mux` instead — this script is for
# producing a proper .app bundle (Info.plist + app icon + SwiftTerm resource bundle) that
# launches as a normal windowed app and can be moved to /Applications.
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

BIN_NAME="Mux"        # SwiftPM executable target (built binary name) — keep as "Mux"
APP_NAME="TFA"        # user-facing app/bundle name
BUNDLE_ID="com.tfa.app"
VERSION="0.27.0"

# Code signing / notarization (Developer ID). The signing identity is auto-detected from the keychain
# (the first "Developer ID Application" identity) so no personal name/team is hardcoded in this repo;
# override with TFA_SIGN_ID if you have several. A public clone without any Developer ID cert falls
# back to ad-hoc signing automatically. Set NOTARIZE=1 to also submit to Apple's notary service and
# staple the ticket (needs network + the `TFA_NOTARY_PROFILE` keychain profile; a few minutes).
SIGN_ID="${TFA_SIGN_ID:-$(security find-identity -v -p codesigning 2>/dev/null \
  | grep -m1 "Developer ID Application" | sed -E 's/^[^"]*"(.*)".*/\1/')}"
NOTARY_PROFILE="${TFA_NOTARY_PROFILE:-TFA-notary}"
ENTITLEMENTS="$ROOT/scripts/TFA.entitlements"

echo "==> swift build -c $CONFIG"
swift build -c "$CONFIG"

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN="$BIN_DIR/$BIN_NAME"
if [[ ! -x "$BIN" ]]; then
  echo "error: built executable not found at $BIN" >&2
  exit 1
fi

APP="$ROOT/$APP_NAME.app"
echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Bundle executable is named after the app (CFBundleExecutable=TFA), copied from the Mux binary.
cp "$BIN" "$APP/Contents/MacOS/$APP_NAME"
# The bundled axis-claude CLI lives next to it; TFA launches it from there.
if [[ -x "$BIN_DIR/axis-claude" ]]; then
  cp "$BIN_DIR/axis-claude" "$APP/Contents/MacOS/axis-claude"
fi
# The `tfa` CLI the 主管 / ticket terminals use; TFA links ~/.tfa/bin/tfa to it at launch. It lives in
# Contents/Helpers — NOT next to the app binary: the default macOS volume is case-insensitive, so
# Contents/MacOS/tfa would overwrite Contents/MacOS/TFA.
if [[ -x "$BIN_DIR/tfa" ]]; then
  mkdir -p "$APP/Contents/Helpers"
  cp "$BIN_DIR/tfa" "$APP/Contents/Helpers/tfa"
fi

# App icon: build AppIcon.icns from Icon.png (repo root) into Resources, if present. The standard
# macOS iconset needs 16/32/128/256/512 at @1x and @2x; sips downscales the single source PNG to
# each, then iconutil packs them. CFBundleIconFile is added to Info.plist only when the icns exists.
ICON_SRC="$ROOT/Icon.png"
ICON_PLIST=""
if [[ -f "$ICON_SRC" ]]; then
  echo "==> generating AppIcon.icns from Icon.png"
  ICONSET_DIR="$(mktemp -d)"
  ICONSET="$ICONSET_DIR/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z "$s" "$s"             "$ICON_SRC" --out "$ICONSET/icon_${s}x${s}.png"    >/dev/null
    sips -z "$((s*2))" "$((s*2))" "$ICON_SRC" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
  rm -rf "$ICONSET_DIR"
  ICON_PLIST=$'\n    <key>CFBundleIconFile</key>          <string>AppIcon</string>'
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>               <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>        <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>         <string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key>         <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>        <string>APPL</string>
    <key>CFBundleShortVersionString</key> <string>$VERSION</string>
    <key>CFBundleVersion</key>            <string>$VERSION</string>
    <key>LSMinimumSystemVersion</key>     <string>14.0</string>
    <key>NSHighResolutionCapable</key>    <true/>${ICON_PLIST}
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>com.tfa.app.url</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>tfa</string>
            </array>
        </dict>
    </array>
    <key>NSPrincipalClass</key>           <string>NSApplication</string>
</dict>
</plist>
PLIST

# SwiftPM resource bundles (SwiftTerm ships a Metal shader bundle). In a .app, Bundle.module
# resolves these from Contents/Resources (= Bundle.main.resourceURL). Do NOT place them in
# Contents/MacOS — a nested .bundle there breaks `codesign`'s app-bundle format.
shopt -s nullglob
for b in "$BIN_DIR"/*.bundle; do
  cp -R "$b" "$APP/Contents/Resources/"
done
shopt -u nullglob

# Pre-built Web Workbench SPA assets (served by the built-in WebWorkbenchServer).
if [[ -d "$ROOT/Resources/web-workbench" ]]; then
  rm -rf "$APP/Contents/Resources/web-workbench"
  cp -R "$ROOT/Resources/web-workbench" "$APP/Contents/Resources/web-workbench"
fi

# --- Code signing ------------------------------------------------------------------------------
# Prefer the Developer ID identity (stable signature → TCC grants persist, app double-clicks open,
# notarizable). Fall back to ad-hoc so an open-source clone without the cert still gets a runnable
# app. Sign INSIDE-OUT: nested bundles first, then the app last (Apple deprecated `codesign --deep`).
if [[ -n "$SIGN_ID" ]] && security find-identity -v -p codesigning 2>/dev/null | grep -qF "$SIGN_ID"; then
  echo "==> signing with: $SIGN_ID"
  # Sign any nested bundle that actually CONTAINS Mach-O code (frameworks/plugins). SwiftPM resource
  # bundles (e.g. SwiftTerm's flat Shaders.metal bundle) carry no executable and aren't signable as
  # bundles — they're sealed as resources by the app signature below, so skip them.
  sign_with_devid() {
    if codesign --force --options runtime --timestamp "$@" 2>/dev/null; then
      return 0
    fi
    if [[ "${NOTARIZE:-0}" == "1" ]]; then
      codesign --force --options runtime --timestamp "$@"
    else
      echo "    (timestamp service unreachable; signing locally with --timestamp=none)"
      codesign --force --options runtime --timestamp=none "$@"
    fi
  }
  while IFS= read -r -d '' nb; do
    if find "$nb" -type f -exec sh -c 'file -b "$1" | grep -q "Mach-O"' _ {} \; -print -quit | grep -q .; then
      sign_with_devid --sign "$SIGN_ID" "$nb"
    fi
  done < <(find "$APP/Contents/Resources" -name "*.bundle" -print0)
  # Helper executables are signed on their own (hardened runtime) before the app seals them.
  for helper in MacOS/axis-claude Helpers/tfa; do
    if [[ -f "$APP/Contents/$helper" ]]; then
      sign_with_devid --sign "$SIGN_ID" "$APP/Contents/$helper"
    fi
  done
  sign_with_devid --entitlements "$ENTITLEMENTS" --sign "$SIGN_ID" "$APP"
  codesign --verify --strict --verbose=2 "$APP"
  SIGNED_DEVID=1
else
  echo "==> Developer ID identity not found — ad-hoc signing (run-only, not distributable)"
  codesign --force --deep --sign - "$APP"
  SIGNED_DEVID=0
fi

# --- Notarization (optional: NOTARIZE=1) -------------------------------------------------------
if [[ "${NOTARIZE:-0}" == "1" && "$SIGNED_DEVID" == "1" ]]; then
  ZIP="$ROOT/$APP_NAME.app.zip"
  echo "==> notarizing (submit + wait + staple) via profile '$NOTARY_PROFILE'"
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  rm -f "$ZIP"; ditto -c -k --keepParent "$APP" "$ZIP"   # re-zip the STAPLED app for release upload
  echo "    notarized + stapled; release zip: $ZIP"
elif [[ "${NOTARIZE:-0}" == "1" ]]; then
  echo "==> NOTARIZE=1 ignored (app is only ad-hoc signed — need the Developer ID cert)"
fi

echo "==> done: $APP"
echo "    run with: open \"$APP\"   (or move it to /Applications)"
