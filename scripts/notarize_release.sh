#!/usr/bin/env bash
set -euo pipefail

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

DRY_RUN=0
DEVELOPER_ID_APP="${DEVELOPER_ID_APP:-}"
NOTARYTOOL_PROFILE="${NOTARYTOOL_PROFILE:-}"
OUTPUT_DIR="${OUTPUT_DIR:-$REPO_ROOT/build/release}"
SCHEME="CmdRack"
CONFIGURATION="Release"
ENTITLEMENTS_REL="App/CmdRack.entitlements"
DMG_VOLUME_NAME="CmdRack"

usage() {
    cat <<EOF
Usage: $SCRIPT_NAME [options]

Build, Developer ID inside-out sign, package (.dmg), notarize, staple, and
Gatekeeper-assess CmdRack.app for macOS distribution outside the Mac App Store.

Required (via environment or flags, except with --dry-run / --help):
  DEVELOPER_ID_APP            Developer ID Application signing identity
                              (e.g. "Developer ID Application: Example Corp (TEAMID)")
  NOTARYTOOL_PROFILE          Keychain profile name created with
                              'xcrun notarytool store-credentials'

Options:
  --developer-id <identity>   Override DEVELOPER_ID_APP signing identity
  --notary-profile <profile>  Override NOTARYTOOL_PROFILE keychain profile
  --output-dir <dir>          Output directory for archive, signed .app, and .dmg
                              (default: <repo>/build/release)
  --dry-run                   Validate arguments, required files, and macOS tooling
                              and print planned pipeline commands without mutating files
  -h, --help                  Show this help message and exit

Examples:
  $SCRIPT_NAME --dry-run
  DEVELOPER_ID_APP="Developer ID Application: Example (TEAMID)" \\
    NOTARYTOOL_PROFILE="cmdrack-notary" \\
    $SCRIPT_NAME
EOF
}

log_step() {
    printf '\n==> %s\n' "$1"
}

run_cmd() {
    if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '[dry-run] '
        printf '%q ' "$@"
        printf '\n'
    else
        printf '+ '
        printf '%q ' "$@"
        printf '\n'
        "$@"
    fi
}

require_command() {
    local cmd="$1"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: Required command not found in PATH: $cmd" >&2
        exit 1
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --developer-id)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --developer-id requires a value." >&2
                exit 2
            fi
            DEVELOPER_ID_APP="$2"
            shift 2
            ;;
        --notary-profile)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --notary-profile requires a value." >&2
                exit 2
            fi
            NOTARYTOOL_PROFILE="$2"
            shift 2
            ;;
        --output-dir)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --output-dir requires a value." >&2
                exit 2
            fi
            OUTPUT_DIR="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option: $1" >&2
            echo "Run '$SCRIPT_NAME --help' for usage." >&2
            exit 2
            ;;
    esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "ERROR: $SCRIPT_NAME must run on macOS." >&2
    exit 1
fi

# Validate required tooling and repository inputs in both live and --dry-run modes.
for tool in xcodegen xcodebuild codesign ditto hdiutil xcrun spctl; do
    require_command "$tool"
done

if ! xcrun --find notarytool >/dev/null 2>&1; then
    echo "ERROR: 'xcrun notarytool' is unavailable. Install Xcode Command Line Tools / Xcode." >&2
    exit 1
fi

if ! xcrun --find stapler >/dev/null 2>&1; then
    echo "ERROR: 'xcrun stapler' is unavailable. Install Xcode Command Line Tools / Xcode." >&2
    exit 1
fi

ENTITLEMENTS_PATH="$REPO_ROOT/$ENTITLEMENTS_REL"
if [[ ! -f "$REPO_ROOT/project.yml" ]]; then
    echo "ERROR: Missing XcodeGen spec at $REPO_ROOT/project.yml" >&2
    exit 1
fi

if [[ ! -f "$ENTITLEMENTS_PATH" ]]; then
    echo "ERROR: Missing entitlements file at $ENTITLEMENTS_PATH" >&2
    exit 1
fi

if [[ -z "$OUTPUT_DIR" || "$OUTPUT_DIR" == "/" ]]; then
    echo "ERROR: OUTPUT_DIR must be a non-empty, non-root directory path." >&2
    exit 2
fi

if [[ "$DRY_RUN" -eq 0 ]]; then
    if [[ -z "$DEVELOPER_ID_APP" ]]; then
        echo "ERROR: DEVELOPER_ID_APP is required (set env var or pass --developer-id)." >&2
        exit 2
    fi
    if [[ -z "$NOTARYTOOL_PROFILE" ]]; then
        echo "ERROR: NOTARYTOOL_PROFILE is required (set env var or pass --notary-profile)." >&2
        exit 2
    fi
else
    DEVELOPER_ID_APP="${DEVELOPER_ID_APP:-<DEVELOPER_ID_APP>}"
    NOTARYTOOL_PROFILE="${NOTARYTOOL_PROFILE:-<NOTARYTOOL_PROFILE>}"
fi

ARCHIVE_PATH="$OUTPUT_DIR/CmdRack.xcarchive"
APP_BUNDLE="$OUTPUT_DIR/CmdRack.app"
HELPER_CLI="$APP_BUNDLE/Contents/Helpers/cmdrack"
FRAMEWORKS_DIR="$APP_BUNDLE/Contents/Frameworks"
DMG_PATH="$OUTPUT_DIR/CmdRack.dmg"
DMG_STAGE_DIR=""

cleanup() {
    if [[ "$DRY_RUN" -eq 0 && -n "$DMG_STAGE_DIR" && -d "$DMG_STAGE_DIR" ]]; then
        rm -rf "$DMG_STAGE_DIR"
    fi
}
trap cleanup EXIT

cd "$REPO_ROOT"

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "Dry-run mode enabled: tooling and repository inputs verified; no files will be modified."
    echo "  Repo root:          $REPO_ROOT"
    echo "  Output dir:         $OUTPUT_DIR"
    echo "  Entitlements:       $ENTITLEMENTS_REL"
    echo "  Signing identity:   $DEVELOPER_ID_APP"
    echo "  Notary profile:     $NOTARYTOOL_PROFILE"
fi

# 1. Generate Xcode project from project.yml
log_step "1/8 Generating CmdRack.xcodeproj via XcodeGen"
run_cmd xcodegen generate

# 2. Build Release archive
log_step "2/8 Archiving CmdRack ($CONFIGURATION)"
if [[ "$DRY_RUN" -eq 0 ]]; then
    mkdir -p "$OUTPUT_DIR"
    rm -rf "$ARCHIVE_PATH" "$APP_BUNDLE" "$DMG_PATH"
fi
run_cmd xcodebuild archive \
    -project CmdRack.xcodeproj \
    -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" \
    -destination 'generic/platform=macOS' \
    -archivePath "$ARCHIVE_PATH" \
    -skipPackagePluginValidation

# 3. Copy archived app bundle and sign inside-out with Hardened Runtime + timestamp
log_step "3/8 Copying CmdRack.app and signing inside-out (Helpers/cmdrack -> Frameworks -> CmdRack.app)"
run_cmd ditto "$ARCHIVE_PATH/Products/Applications/CmdRack.app" "$APP_BUNDLE"

if [[ "$DRY_RUN" -eq 0 && ! -f "$HELPER_CLI" ]]; then
    echo "ERROR: Expected embedded CLI binary missing at $HELPER_CLI" >&2
    exit 1
fi

run_cmd codesign --force --options runtime --timestamp \
    --sign "$DEVELOPER_ID_APP" \
    "$HELPER_CLI"

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] If present, sign nested dylibs/frameworks inside $FRAMEWORKS_DIR with --force --options runtime --timestamp"
elif [[ -d "$FRAMEWORKS_DIR" ]]; then
    while IFS= read -r -d '' nested_binary; do
        run_cmd codesign --force --options runtime --timestamp \
            --sign "$DEVELOPER_ID_APP" \
            "$nested_binary"
    done < <(find "$FRAMEWORKS_DIR" -type f \( -name '*.dylib' -o -name '*.so' \) -print0 | sort -z)

    while IFS= read -r -d '' nested_bundle; do
        run_cmd codesign --force --options runtime --timestamp \
            --sign "$DEVELOPER_ID_APP" \
            "$nested_bundle"
    done < <(find "$FRAMEWORKS_DIR" -depth -type d \( -name '*.framework' -o -name '*.xpc' \) -print0)
fi

run_cmd codesign --force --options runtime --timestamp \
    --entitlements "$ENTITLEMENTS_REL" \
    --sign "$DEVELOPER_ID_APP" \
    "$APP_BUNDLE"

# 4. Verify deep strict signature on outer app bundle and embedded CLI helper
log_step "4/8 Verifying strict code signatures"
run_cmd codesign --verify --strict --verbose=2 "$HELPER_CLI"
run_cmd codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

# 5. Package compressed UDZO DMG and sign the DMG container
log_step "5/8 Creating and signing CmdRack.dmg"
if [[ "$DRY_RUN" -eq 1 ]]; then
    DMG_SRC_ARG="<tmp-dmg-stage>"
    echo "[dry-run] Stage $APP_BUNDLE and /Applications symlink in $DMG_SRC_ARG"
else
    DMG_STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cmdrack-dmg-stage.XXXXXX")"
    DMG_SRC_ARG="$DMG_STAGE_DIR"
    ditto "$APP_BUNDLE" "$DMG_STAGE_DIR/CmdRack.app"
    ln -s /Applications "$DMG_STAGE_DIR/Applications"
fi

run_cmd hdiutil create \
    -volname "$DMG_VOLUME_NAME" \
    -srcfolder "$DMG_SRC_ARG" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

run_cmd codesign --force --timestamp \
    --sign "$DEVELOPER_ID_APP" \
    "$DMG_PATH"

# 6. Submit DMG to Apple Notary Service and wait for completion
log_step "6/8 Submitting CmdRack.dmg to Apple Notary Service"
run_cmd xcrun notarytool submit "$DMG_PATH" \
    --keychain-profile "$NOTARYTOOL_PROFILE" \
    --wait

# 7. Staple and validate notarization ticket on both standalone bundle and DMG
log_step "7/8 Stapling and validating notarization ticket on CmdRack.app and CmdRack.dmg"
run_cmd xcrun stapler staple "$APP_BUNDLE"
run_cmd xcrun stapler validate "$APP_BUNDLE"
run_cmd xcrun stapler staple "$DMG_PATH"
run_cmd xcrun stapler validate "$DMG_PATH"

# 8. Final Gatekeeper assessment
log_step "8/8 Running final Gatekeeper assessments (spctl)"
run_cmd spctl --assess --type execute --verbose=4 "$APP_BUNDLE"
run_cmd spctl --assess --type open --context context:primary-signature --verbose=4 "$DMG_PATH"

if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '\nDry-run completed cleanly. Ready for live Developer ID release notarization.\n'
else
    printf '\nRelease notarization complete:\n  App: %s\n  DMG: %s\n' "$APP_BUNDLE" "$DMG_PATH"
fi
