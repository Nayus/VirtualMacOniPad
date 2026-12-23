#!/bin/bash
# One-command macOS builder for VirtualMacOniPad Merged Edition
# (netsflex 2.2.0beta2 macOS 27 GPU/PVG/Touch + LemomQ 1.2.4 ControlBridge/Clipboard/Pause/TimeSync)
#
# Usage:
#   bash build-on-mac.sh
#   bash build-on-mac.sh --release-version 2.2.0beta2-merged --build-number 1006
#
# Optional environment variables:
#   UPSTREAM_124_DEB=/path/to/VirtualMac_1.2.4.deb
#   UPSTREAM_200_DEB=/path/to/VirtualMac_2.0.0beta1_1001.deb
#   OUTPUT_DIR=/path/to/output

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"
UPSTREAM_DIR="${UPSTREAM_DIR:-$REPO_ROOT/.upstream-debs}"
OUTPUT_DIR="${OUTPUT_DIR:-$REPO_ROOT/output}"

UPSTREAM_124_URL="https://github.com/nfzerox/VirtualMacOniPad/releases/download/1.2.4/VirtualMac_1.2.4.deb"
UPSTREAM_124_SHA256="d8765adda6257fa7712aeae126c7992c952f151519375b0224520ecfea50a078"

UPSTREAM_200_URL="https://github.com/liukaixiang817/VirtualMacOniPad/releases/download/2.0.0beta1/VirtualMac_2.0.0beta1_1001.deb"
UPSTREAM_200_SHA256="853d6a92ead26f0e8cf001d0302f9211db5a676d5260ff4a45e18309e8800ed0"

echo "==> Checking macOS build prerequisites..."
for cmd in xcrun python3 ldid codesign plutil sips iconutil curl shasum; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: missing required tool '$cmd'" >&2
        if [[ "$cmd" == "ldid" ]]; then
            echo "Install ldid with Homebrew: brew install ldid-procursus (or brew install ldid)" >&2
        elif [[ "$cmd" == "xcrun" ]]; then
            echo "Install full Xcode from the App Store and run: sudo xcode-select -s /Applications/Xcode.app" >&2
        fi
        exit 1
    fi
done

echo "  macOS SDK : $(xcrun --sdk macosx --show-sdk-path)"
echo "  iOS SDK   : $(xcrun --sdk iphoneos --show-sdk-path)"
echo "  ldid      : $(command -v ldid)"
echo "  python3   : $(python3 --version)"

# Restore executable bits in case the repository was unpacked from a Windows zip/tarball.
chmod +x "$REPO_ROOT/build-on-mac.sh"
find "$REPO_ROOT/VirtualMac/scripts" "$REPO_ROOT/VirtualMac/vz" -type f \( -name '*.sh' -o -name '*.py' \) -exec chmod +x {} +

fetch_and_verify() {
    local target="$1"
    local url="$2"
    local expected_sha="$3"
    local label="$4"

    mkdir -p "$(dirname "$target")"
    if [[ -f "$target" ]]; then
        local actual
        actual="$(shasum -a 256 "$target" | cut -d ' ' -f1)"
        if [[ "$actual" == "$expected_sha" ]]; then
            echo "  [ok] $label verified ($target)"
            return 0
        fi
        echo "  [warn] $label SHA-256 mismatch; re-downloading..."
        rm -f "$target"
    fi

    echo "  [dl] Downloading $label..."
    curl -fL --retry 3 --retry-delay 2 -o "${target}.part" "$url"
    local actual
    actual="$(shasum -a 256 "${target}.part" | cut -d ' ' -f1)"
    if [[ "$actual" != "$expected_sha" ]]; then
        rm -f "${target}.part"
        echo "ERROR: SHA-256 mismatch for $label (got $actual, expected $expected_sha)" >&2
        exit 1
    fi
    mv -f "${target}.part" "$target"
    echo "  [ok] $label downloaded and verified"
}

DEB_124="${UPSTREAM_124_DEB:-}"
if [[ -z "$DEB_124" ]]; then
    if [[ -f "$REPO_ROOT/VirtualMac_1.2.4.deb" ]]; then
        DEB_124="$REPO_ROOT/VirtualMac_1.2.4.deb"
    else
        DEB_124="$UPSTREAM_DIR/VirtualMac_1.2.4.deb"
    fi
fi

DEB_200="${UPSTREAM_200_DEB:-}"
if [[ -z "$DEB_200" ]]; then
    if [[ -f "$REPO_ROOT/VirtualMac_2.0.0beta1_1001.deb" ]]; then
        DEB_200="$REPO_ROOT/VirtualMac_2.0.0beta1_1001.deb"
    else
        DEB_200="$UPSTREAM_DIR/VirtualMac_2.0.0beta1_1001.deb"
    fi
fi

echo "==> Preparing upstream base packages..."
fetch_and_verify "$DEB_124" "$UPSTREAM_124_URL" "$UPSTREAM_124_SHA256" "VirtualMac_1.2.4.deb"
fetch_and_verify "$DEB_200" "$UPSTREAM_200_URL" "$UPSTREAM_200_SHA256" "VirtualMac_2.0.0beta1_1001.deb"

echo "==> Running localization audit..."
python3 "$REPO_ROOT/VirtualMac/scripts/validate-localizations.py"

if [[ $# -eq 0 ]]; then
    set -- --release-version 2.2.0beta2-merged --build-number 1006
fi

echo "==> Building standalone Virtual Mac 2 merged .deb..."
bash "$REPO_ROOT/VirtualMac/scripts/development/build-virtualmac2-release.sh" \
    "$DEB_124" "$DEB_200" "$OUTPUT_DIR" "$@"

echo
echo "==> Build complete!"
ls -lh "$OUTPUT_DIR"
cat "$OUTPUT_DIR/SHA256SUMS"
