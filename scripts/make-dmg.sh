#!/usr/bin/env bash
#
# Builds MacOS Spice Client (Release, universal by default) and packages it in a DMG.
# This is the same layout the Release workflow publishes: the .app plus an /Applications
# symlink, compressed as UDZO, with a .sha256 file next to it.
#
# Usage:
#   scripts/make-dmg.sh                         # dev build 0.0.0; pass --version for a release
#   scripts/make-dmg.sh --version 0.2.0         # explicit version
#   scripts/make-dmg.sh --archs arm64           # faster local build
#   scripts/make-dmg.sh --app path/to.app       # package an existing signed app
#   scripts/make-dmg.sh --skip-tests            # skip `swift test`
#
# Requirements: Xcode 26+ (with the Metal Toolchain component), macOS 26+.
# The app is ad-hoc signed (no Developer ID), so Gatekeeper asks once on first launch.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="MacOS Spice Client"
DMG_PREFIX="MacOS-Spice-Client"
CONFIGURATION="Release"
ARCHS="arm64 x86_64"
OUTPUT_DIR="$ROOT/build"
VERSION=""
VERSION_EXPLICIT=0
BUILD_NUMBER=""
APP_PATH=""
SKIP_TESTS=0
SKIP_SIGNATURE_CHECK=0

usage() {
    sed -n '3,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

while (($#)); do
    case "$1" in
        --version)
            [[ $# -ge 2 ]] || die "--version needs a value"
            VERSION="$2"; VERSION_EXPLICIT=1; shift 2 ;;
        --build-number)
            [[ $# -ge 2 ]] || die "--build-number needs a value"
            BUILD_NUMBER="$2"; shift 2 ;;
        --archs)
            [[ $# -ge 2 ]] || die "--archs needs a value"
            ARCHS="$2"; shift 2 ;;
        --output)
            [[ $# -ge 2 ]] || die "--output needs a directory"
            OUTPUT_DIR="$2"; shift 2 ;;
        --app)
            [[ $# -ge 2 ]] || die "--app needs a path"
            APP_PATH="$2"; shift 2 ;;
        --skip-tests)
            SKIP_TESTS=1; shift ;;
        --skip-signature-check)
            SKIP_SIGNATURE_CHECK=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            die "unknown option '$1' (try --help)" ;;
    esac
done

[[ "$(uname -s)" == "Darwin" ]] || die "this script builds a macOS app and must run on macOS"

if [[ -z "$APP_PATH" ]]; then
    command -v xcodebuild >/dev/null 2>&1 || die "xcodebuild not found; install Xcode 26+ and run 'xcode-select -s /Applications/Xcode.app'"
    xcodebuild -version >/dev/null 2>&1 || die "xcodebuild cannot run; select a full Xcode installation, not Command Line Tools"
fi
command -v hdiutil >/dev/null 2>&1 || die "hdiutil not found"
command -v shasum >/dev/null 2>&1 || die "shasum not found"

mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

if [[ -z "$VERSION" ]]; then
    # Never derive the version from `git describe`: inherited upstream tags (0.1.0/0.1.1) would
    # name fork bytes as an upstream release. CI must pass --version explicitly.
    if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
        die "--version is required in CI; refusing to name a build from git tags"
    fi
    VERSION="0.0.0"
    printf 'warning: no --version given; using development version 0.0.0 (pass --version for a release build)\n' >&2
fi
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.]+)?$ ]]; then
    die "version '$VERSION' is not a version like 0.2.0 or 0.2.0-beta.1"
fi

if [[ -z "$BUILD_NUMBER" ]]; then
    BUILD_NUMBER="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"
fi

if [[ -z "$APP_PATH" ]]; then
    if ((SKIP_TESTS == 0)); then
        printf '==> Testing SpiceKit\n'
        (cd "$ROOT/Packages/SpiceKit" && swift test)
    fi

    DERIVED_DATA="$OUTPUT_DIR/DerivedData"
    LOG="$OUTPUT_DIR/xcodebuild.log"
    printf '==> Building %s %s (%s)\n' "$APP_NAME" "$VERSION" "$ARCHS"
    set -o pipefail
    xcodebuild \
        -project "$ROOT/SpiceClient.xcodeproj" \
        -scheme SpiceClient \
        -configuration "$CONFIGURATION" \
        -destination 'generic/platform=macOS' \
        -derivedDataPath "$DERIVED_DATA" \
        ARCHS="$ARCHS" ONLY_ACTIVE_ARCH=NO \
        MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
        CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
        build 2>&1 | tee "$LOG"
    if grep -Eq '\.swift:[0-9]+:[0-9]+: warning' "$LOG"; then
        die "Swift warnings found in the build (see $LOG)"
    fi
    APP_PATH="$DERIVED_DATA/Build/Products/$CONFIGURATION/$APP_NAME.app"
fi

[[ -d "$APP_PATH" ]] || die "app bundle not found at '$APP_PATH'"
APP_PATH="$(cd "$(dirname "$APP_PATH")" && pwd)/$(basename "$APP_PATH")"
# The About panel reads this value. Never ship a DMG whose app bundle disagrees with the
# name/version of the artifact (the historical 0.1/0.5 mismatch).
BUILT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)"
[[ "$BUILT_VERSION" == "$VERSION" ]] || die "app bundle version '$BUILT_VERSION' does not match requested '$VERSION'"
APP_BASENAME="$(basename "$APP_PATH")"
[[ "$APP_BASENAME" == *.app ]] || die "'$APP_PATH' is not an .app bundle"

if ((SKIP_SIGNATURE_CHECK == 0)); then
    printf '==> Verifying signature and entitlements\n'
    codesign --verify --deep --strict --verbose=2 "$APP_PATH"
    entitlements="$(mktemp)"
    trap 'rm -f "$entitlements"' EXIT
    codesign -d --entitlements :- "$APP_PATH" > "$entitlements" 2>/dev/null || true
    if grep -q 'get-task-allow' "$entitlements"; then
        die "release build allows debugger attachment (get-task-allow)"
    fi
    if command -v lipo >/dev/null 2>&1; then
        printf '    architectures: %s\n' "$(lipo -archs "$APP_PATH/Contents/MacOS/${APP_BASENAME%.app}")"
    fi
fi

if ((VERSION_EXPLICIT == 0)); then
    plist_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)"
    if [[ -n "$plist_version" ]]; then VERSION="$plist_version"; fi
    if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.]+)?$ ]]; then
        die "version '$VERSION' from '$APP_BASENAME' is not a version like 0.2.0"
    fi
fi

STAGE="$OUTPUT_DIR/dmg-stage"
DMG="$OUTPUT_DIR/$DMG_PREFIX-$VERSION.dmg"
printf '==> Staging %s\n' "$APP_BASENAME"
rm -rf "$STAGE"
mkdir -p "$STAGE"
ditto "$APP_PATH" "$STAGE/$APP_BASENAME"
ln -s /Applications "$STAGE/Applications"

printf '==> Creating %s\n' "$DMG"
rm -f "$DMG" "$DMG.sha256"
for attempt in 1 2 3 4 5; do
    if hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"; then
        break
    fi
    [[ "$attempt" == 5 ]] && die "hdiutil failed after 5 attempts"
    sleep 5
done
hdiutil verify "$DMG" >/dev/null

SHA256="$(shasum -a 256 "$DMG" | awk '{print $1}')"
printf '%s  %s\n' "$SHA256" "$(basename "$DMG")" > "$DMG.sha256"

printf '\nDMG:     %s\n' "$DMG"
printf 'SHA-256: %s\n' "$SHA256"
printf 'Checksum file: %s.sha256\n' "$DMG"
# Machine-readable lines for CI or other scripts.
printf 'dmg_path=%s\n' "$DMG"
printf 'dmg_sha256=%s\n' "$SHA256"
