#!/bin/bash

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

need_command codesign
need_command iconutil
need_command sips
need_command xcrun

OUT="${VZ_GUEST_TOOLS_BUILD:-$VZ_BUILD_ROOT/guest-tools}"
OPENGL_OUT="$VZ_BUILD_ROOT/guest-opengl"
APP="$OUT/Virtual Mac Guest Tools.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
SYMBOL_CATALOG="$OUT/VirtualMacGuestTools.xcassets"

bash "$SCRIPT_DIR/development/build-opengl-guest-compat.sh"
# Guest half of the host control bridge (vsock :9960 daemon + CLI).
CONTROLBRIDGE_OUT="$OUT/controlbridge"
rm -rf "$CONTROLBRIDGE_OUT"
OUT="$CONTROLBRIDGE_OUT" bash "$VZ_REPO_ROOT/vz/guest/controlbridge/build.sh"
need_file "$CONTROLBRIDGE_OUT/vmhostd"
need_file "$CONTROLBRIDGE_OUT/vmhostctl"

# Menu-bar panel for the control bridge (guest GUI + bidirectional clipboard sync).
PANEL_OUT="$OUT/controlbridge-panel"
rm -rf "$PANEL_OUT"
OUT="$PANEL_OUT" bash "$VZ_REPO_ROOT/vz/guest/controlbridge/panel/build.sh"
need_file "$PANEL_OUT/VMHostControls.app/Contents/MacOS/VMHostControls"

# Native ControlCenter hook (arm64/arm64e dylib) + root enable/disable helper.
# Optional: VZGuestTools.m guards installation on its presence, so if a CI SDK
# omits PrivateFrameworks/DisplayServices.framework we warn and keep building
# the core ControlBridge (vmhostd + vmhostctl + VMHostControls.app clipboard).
NATIVECC_OUT="$OUT/controlbridge-nativecc"
NATIVECC_BUILT=0
rm -rf "$NATIVECC_OUT"
if OUT="$NATIVECC_OUT" bash "$VZ_REPO_ROOT/vz/guest/controlbridge/nativecc/build.sh"; then
    need_file "$NATIVECC_OUT/nativecc.dylib"
    need_file "$NATIVECC_OUT/vmhostcc"
    NATIVECC_BUILT=1
else
    echo "WARNING: optional nativecc hook failed to build on this SDK; continuing without nativecc (ControlBridge clipboard & panel are unaffected)." >&2
fi

# Apple ID / iCloud / APNs / IDS compatibility suite (loopback Anisette daemon
# + universal compat dylibs + root launchd override helper).
APPLEAUTH_OUT="$OUT/appleauth"
APPLEAUTH_BUILT=0
rm -rf "$APPLEAUTH_OUT"
if python3 "$VZ_REPO_ROOT/vz/guest/appleauth/build.py" --output "$APPLEAUTH_OUT"; then
    need_file "$APPLEAUTH_OUT/vmhostanisetted"
    need_file "$APPLEAUTH_OUT/libvirtualmac_apple_auth.dylib"
    need_file "$APPLEAUTH_OUT/libvirtualmac_ids_compat.dylib"
    need_file "$APPLEAUTH_OUT/vmhostauth"
    APPLEAUTH_BUILT=1
else
    echo "WARNING: optional appleauth suite failed to build; continuing without Apple ID compatibility payload." >&2
fi

rm -rf "$APP" "$OUT/VirtualMac.iconset" "$OUT/payload" "$SYMBOL_CATALOG"
rm -f "$OUT/VirtualMacGuestTools.arm64" \
    "$OUT/VirtualMacGuestTools.x86_64" \
    "$OUT/OpenGLPVGCompat.dylib" \
    "$OUT/com.mac.virtual.guest-tools.plist" \
    "$OUT/com.mac.virtual.network-watchdog.plist" \
    "$OUT/com.mac.virtual.opengl-compat.plist" \
    "$OUT/Virtual Mac OpenGL Acceleration" \
    "$OUT/VirtualMacGuestTools.tar.gz"
mkdir -p "$MACOS" "$RESOURCES"
cp "$VZ_REPO_ROOT/vz/guest/VirtualMacGuestTools-Info.plist" \
    "$CONTENTS/Info.plist"
plutil -replace CFBundleShortVersionString -string \
    "${VZ_RELEASE_VERSION:-1.2.4}" "$CONTENTS/Info.plist"

for architecture in arm64 x86_64; do
    xcrun --sdk macosx clang -arch "$architecture" -fblocks \
        -mmacosx-version-min=12.0 -framework AppKit \
        "$VZ_REPO_ROOT/vz/guest/VirtualMacGuestToolsApp.m" \
        -o "$OUT/VirtualMacGuestTools.$architecture"
done
xcrun lipo -create "$OUT/VirtualMacGuestTools.arm64" \
    "$OUT/VirtualMacGuestTools.x86_64" -output "$MACOS/Virtual Mac Guest Tools"

cp -R "$VZ_REPO_ROOT/assets/GuestToolsSymbols.xcassets" "$SYMBOL_CATALOG"
for symbol in vm.laptopcomputer vm.laptopcomputer.badge.checkmark; do
    symbolset="$SYMBOL_CATALOG/$symbol.symbolset"
    cp "$VZ_REPO_ROOT/assets/icons/$symbol.svg" "$symbolset/$symbol.svg"
done
xcrun actool --compile "$RESOURCES" --platform macosx \
    --minimum-deployment-target 12.0 "$SYMBOL_CATALOG" >/dev/null
for localization in "$VZ_REPO_ROOT/resources/Localizations/"*.lproj; do
    destination="$RESOURCES/$(basename "$localization")"
    mkdir -p "$destination"
    cp "$localization/Localizable.strings" "$destination/"
done

ICONSET="$OUT/VirtualMac.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$VZ_REPO_ROOT/assets/VirtualMacGuest.png" \
        --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$VZ_REPO_ROOT/assets/VirtualMacGuest.png" \
        --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$RESOURCES/VirtualMac.icns"

xattr -cr "$APP"
codesign --force --sign - "$APP"

cp "$OPENGL_OUT/OpenGLPVGCompat.dylib" "$OUT/OpenGLPVGCompat.dylib"
cp "$VZ_REPO_ROOT/vz/guest/com.mac.virtual.guest-tools.plist" \
    "$OUT/com.mac.virtual.guest-tools.plist"
cp "$VZ_REPO_ROOT/vz/guest/network-watchdog.sh" \
    "$OUT/network-watchdog.sh"
cp "$VZ_REPO_ROOT/vz/guest/com.mac.virtual.network-watchdog.plist" \
    "$OUT/com.mac.virtual.network-watchdog.plist"
PAYLOAD="$OUT/payload"
mkdir -p "$PAYLOAD/Library/VirtualMac/ControlBridge" \
    "$PAYLOAD/Library/LaunchAgents" "$PAYLOAD/Library/LaunchDaemons"
cp -R "$APP" "$PAYLOAD/Library/VirtualMac/"
cp "$OUT/OpenGLPVGCompat.dylib" "$PAYLOAD/Library/VirtualMac/"
cp "$OUT/network-watchdog.sh" "$PAYLOAD/Library/VirtualMac/"
cp "$OUT/com.mac.virtual.guest-tools.plist" \
    "$PAYLOAD/Library/LaunchAgents/"
cp "$OUT/com.mac.virtual.network-watchdog.plist" \
    "$PAYLOAD/Library/LaunchDaemons/"
# Control bridge payload: root daemon + CLI + menu-bar panel + optional nativecc,
# installed by VZGuestToolsInstallPayload() in the host app.
cp "$CONTROLBRIDGE_OUT/vmhostd" "$CONTROLBRIDGE_OUT/vmhostctl" \
    "$PAYLOAD/Library/VirtualMac/ControlBridge/"
cp "$VZ_REPO_ROOT/vz/guest/controlbridge/vmhostctl.m" \
    "$PAYLOAD/Library/VirtualMac/ControlBridge/vmhostctl.m"
cp "$VZ_REPO_ROOT/vz/guest/controlbridge/README.md" \
    "$PAYLOAD/Library/VirtualMac/ControlBridge/README.md"
cp "$VZ_REPO_ROOT/vz/guest/controlbridge/com.mac.virtual.controlbridge.plist" \
    "$PAYLOAD/Library/LaunchDaemons/"
cp -R "$PANEL_OUT/VMHostControls.app" \
    "$PAYLOAD/Library/VirtualMac/ControlBridge/"
cp "$VZ_REPO_ROOT/vz/guest/controlbridge/panel/com.mac.virtual.controlbridge.panel.plist" \
    "$PAYLOAD/Library/LaunchAgents/"
cp "$VZ_REPO_ROOT/vz/guest/controlbridge/panel/README.md" \
    "$PAYLOAD/Library/VirtualMac/ControlBridge/PANEL-README.md"
if [[ "$NATIVECC_BUILT" == 1 ]]; then
    mkdir -p "$PAYLOAD/Library/VirtualMac/ControlBridge/nativecc"
    cp "$NATIVECC_OUT/nativecc.dylib" "$NATIVECC_OUT/vmhostcc" \
        "$PAYLOAD/Library/VirtualMac/ControlBridge/nativecc/"
    cp "$VZ_REPO_ROOT/vz/guest/controlbridge/nativecc/README.md" \
        "$PAYLOAD/Library/VirtualMac/ControlBridge/nativecc/README.md"
fi
if [[ "$APPLEAUTH_BUILT" == 1 ]]; then
    mkdir -p "$PAYLOAD/Library/VirtualMac/AppleAuth"
    cp "$APPLEAUTH_OUT/vmhostanisetted" \
        "$APPLEAUTH_OUT/libvirtualmac_apple_auth.dylib" \
        "$APPLEAUTH_OUT/libvirtualmac_ids_compat.dylib" \
        "$APPLEAUTH_OUT/vmhostauth" \
        "$PAYLOAD/Library/VirtualMac/AppleAuth/"
    cp "$VZ_REPO_ROOT/vz/guest/appleauth/com.mac.virtual.anisetted.plist" \
        "$VZ_REPO_ROOT/vz/guest/appleauth/com.mac.virtual.appleauth.plist" \
        "$PAYLOAD/Library/LaunchDaemons/"
fi
# Do not encode checkout provenance into the guest payload. macOS 27 launchd
# rejects quarantined LaunchAgents even when their syntax, ownership, and code
# signature are valid.
xattr -cr "$PAYLOAD"
tar -C "$PAYLOAD" -czf "$OUT/VirtualMacGuestTools.tar.gz" Library

printf 'Built %s\n' "$OUT"
