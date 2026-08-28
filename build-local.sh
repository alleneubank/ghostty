#!/bin/bash
# Build Ghostty.app for macOS with symbols and archive dSYM for crash triage.
#
# Usage: ./build-local.sh [--debug] [--clean] [--notarize|--no-notarize] [--run]
#
# The default ReleaseLocal build is signed with the personal Developer ID,
# archives its matching dSYM, and offers to install into /Applications.
# A configured GHOSTTY_NOTARY_PROFILE automatically submits that signed app
# through the selected notarytool Keychain profile and staples the accepted
# ticket required for macOS 15 App Group data protection. --notarize forces
# submission through the configured or default profile; --no-notarize opts out.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
DEFAULT_DEVELOPMENT_TEAM="H93YRR23HH"
DEVELOPER_DIR_PATH="/Applications/Xcode.app/Contents/Developer"
INSTALL_PREFIX="/Applications"
GHOSTTY_BUNDLE_ID="com.mitchellh.ghostty"
DSYM_ARCHIVE="${HOME}/.ghostty-dsyms"

MODE="release"
CLEAN=false
RUN=false
NOTARIZE_MODE="auto"
NOTARIZE=false
NOTARIZED=false
NOTARY_PROFILE=""
INSTALLED_APP_PATH=""
NOTARY_WORK_DIR=""

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

prompt_yes_no() {
    local prompt="$1"
    local reply

    if ! { exec 3<>/dev/tty; } 2>/dev/null; then
        return 1
    fi

    printf '%s [y/N] ' "$prompt" >&3
    if ! read -r reply <&3; then
        exec 3>&-
        return 1
    fi
    exec 3>&-
    case "$reply" in
        y|Y|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

path_is_writable_or_creatable() {
    local path="$1"
    if [[ -e "$path" ]]; then
        [[ -w "$path" ]]
    else
        [[ -w "$(dirname "$path")" ]]
    fi
}

usage() {
    cat <<'EOF'
Usage: ./build-local.sh [--debug] [--clean] [--notarize|--no-notarize] [--run]

Options:
  --debug    Build Debug config (separate bundle ID, safe alongside production)
  --clean    Clean the selected build directory before building
  --notarize Force ReleaseLocal submission, stapling, and verification
  --no-notarize
              Skip notarization even when GHOSTTY_NOTARY_PROFILE is set
  --run      Open the installed app, or the built app if installation is skipped
  -h, --help Show this help

ReleaseLocal builds are signed with a Developer ID and prompt before replacing
/Applications/Ghostty.app. Setting GHOSTTY_NOTARY_PROFILE automatically enables
notarization for the macOS 15 App Group protection guarantee. Debug builds
remain ad-hoc and are never installed or notarized.

Environment:
  GHOSTTY_CODESIGN_IDENTITY  Developer ID Application identity. When unset, the
                             script selects the identity matching the team below.
  GHOSTTY_DEVELOPMENT_TEAM   Apple team ID (default: H93YRR23HH).
  GHOSTTY_NOTARY_PROFILE     notarytool Keychain profile name. A nonempty value
                             automatically enables ReleaseLocal notarization.
                             --notarize defaults to ghostty-notary when unset.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug)
            MODE="debug"
            shift
            ;;
        --clean)
            CLEAN=true
            shift
            ;;
        --notarize)
            if [[ "$NOTARIZE_MODE" == "never" ]]; then
                die "--notarize and --no-notarize are mutually exclusive"
            fi
            NOTARIZE_MODE="always"
            shift
            ;;
        --no-notarize)
            if [[ "$NOTARIZE_MODE" == "always" ]]; then
                die "--notarize and --no-notarize are mutually exclusive"
            fi
            NOTARIZE_MODE="never"
            shift
            ;;
        --run)
            RUN=true
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            die "unknown argument: $1"
            ;;
    esac
done

if [[ "$MODE" == "debug" ]]; then
    if [[ "$NOTARIZE_MODE" == "always" ]]; then
        die "--notarize is only valid for ReleaseLocal builds"
    fi
    BUILD_DIR="${SCRIPT_DIR}/zig-out"
    ZIG_BUILD_ARGS=(-Dxcframework-target=native)
    CONFIG_LABEL="Debug (com.mitchellh.ghostty.debug)"
else
    case "$NOTARIZE_MODE" in
        auto)
            if [[ -n "${GHOSTTY_NOTARY_PROFILE:-}" ]]; then
                NOTARIZE=true
                NOTARY_PROFILE="$GHOSTTY_NOTARY_PROFILE"
                echo "Notarization enabled by GHOSTTY_NOTARY_PROFILE."
            fi
            ;;
        always)
            NOTARIZE=true
            NOTARY_PROFILE="${GHOSTTY_NOTARY_PROFILE:-ghostty-notary}"
            ;;
        never)
            ;;
        *)
            die "invalid notarization mode: ${NOTARIZE_MODE}"
            ;;
    esac
    BUILD_DIR="${SCRIPT_DIR}/macos/build/ReleaseLocal"
    # Build the Zig/XCFramework prerequisites only. The manual Developer ID
    # xcodebuild below must be the sole owner of the ReleaseLocal app bundle;
    # an earlier ad-hoc Xcode pass can race stale nested Sparkle signatures.
    ZIG_BUILD_ARGS=(--release=fast -Dxcframework-target=native -Demit-macos-app=false)
    CONFIG_LABEL="ReleaseLocal (com.mitchellh.ghostty)"
fi

APP_PATH="${BUILD_DIR}/Ghostty.app"
DSYM_PATH="${APP_PATH}.dSYM"
BINARY_PATH="${APP_PATH}/Contents/MacOS/ghostty"

resolve_signing_configuration() {
    local identity_line
    local identity_team=""

    GHOSTTY_CODESIGN_IDENTITY="${GHOSTTY_CODESIGN_IDENTITY:-}"
    GHOSTTY_DEVELOPMENT_TEAM="${GHOSTTY_DEVELOPMENT_TEAM:-}"

    if [[ "$GHOSTTY_CODESIGN_IDENTITY" =~ \(([A-Z0-9]{10})\)$ ]]; then
        identity_team="${BASH_REMATCH[1]}"
    fi
    if [[ -n "$identity_team" && -n "$GHOSTTY_DEVELOPMENT_TEAM" &&
          "$identity_team" != "$GHOSTTY_DEVELOPMENT_TEAM" ]]; then
        die "signing identity team ${identity_team} does not match GHOSTTY_DEVELOPMENT_TEAM=${GHOSTTY_DEVELOPMENT_TEAM}"
    fi

    GHOSTTY_DEVELOPMENT_TEAM="${GHOSTTY_DEVELOPMENT_TEAM:-${identity_team:-$DEFAULT_DEVELOPMENT_TEAM}}"
    if [[ ! "$GHOSTTY_DEVELOPMENT_TEAM" =~ ^[A-Z0-9]{10}$ ]]; then
        die "GHOSTTY_DEVELOPMENT_TEAM must be a 10-character Apple team ID"
    fi
    if [[ "$GHOSTTY_DEVELOPMENT_TEAM" != "$DEFAULT_DEVELOPMENT_TEAM" ]]; then
        die "ReleaseLocal App Group requires team ${DEFAULT_DEVELOPMENT_TEAM}; refusing team ${GHOSTTY_DEVELOPMENT_TEAM}"
    fi

    if [[ -z "$GHOSTTY_CODESIGN_IDENTITY" ]]; then
        while IFS= read -r identity_line; do
            if [[ "$identity_line" =~ \"(Developer\ ID\ Application:.*\(${GHOSTTY_DEVELOPMENT_TEAM}\))\"$ ]]; then
                GHOSTTY_CODESIGN_IDENTITY="${BASH_REMATCH[1]}"
                break
            fi
        done < <(security find-identity -v -p codesigning)
    fi

    if [[ -z "$GHOSTTY_CODESIGN_IDENTITY" ]]; then
        die "no Developer ID Application identity found for team ${GHOSTTY_DEVELOPMENT_TEAM}; set GHOSTTY_CODESIGN_IDENTITY explicitly"
    fi
}

sign_release_app() {
    local host_arch
    local build_user
    local build_logname
    local build_tmpdir
    local entitlements_path
    local signed_app_groups
    local signed_entitlements
    local signing_details

    resolve_signing_configuration
    host_arch="$(uname -m)"
    case "$host_arch" in
        arm64|x86_64) ;;
        *) die "unsupported macOS architecture: ${host_arch}" ;;
    esac

    [[ -d "$DEVELOPER_DIR_PATH" ]] || die "Xcode not found at ${DEVELOPER_DIR_PATH}"
    build_user="${USER:-$(id -un)}"
    build_logname="${LOGNAME:-$build_user}"
    build_tmpdir="${TMPDIR:-/tmp}"
    entitlements_path="${SCRIPT_DIR}/macos/GhosttyReleaseLocal.entitlements"
    [[ -f "$entitlements_path" ]] || die "missing ReleaseLocal entitlements at ${entitlements_path}"

    echo "Signing Ghostty.app with ${GHOSTTY_CODESIGN_IDENTITY}..."
    env -i \
        PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin \
        HOME="$HOME" \
        USER="$build_user" \
        LOGNAME="$build_logname" \
        TMPDIR="$build_tmpdir" \
        DEVELOPER_DIR="$DEVELOPER_DIR_PATH" \
        xcodebuild \
            -project "${SCRIPT_DIR}/macos/Ghostty.xcodeproj" \
            -target Ghostty \
            -configuration ReleaseLocal \
            "SYMROOT=${SCRIPT_DIR}/macos/build" \
            -arch "$host_arch" \
            ONLY_ACTIVE_ARCH=YES \
            CODE_SIGN_STYLE=Manual \
            "CODE_SIGN_IDENTITY=${GHOSTTY_CODESIGN_IDENTITY}" \
            "DEVELOPMENT_TEAM=${GHOSTTY_DEVELOPMENT_TEAM}" \
            build

    [[ -d "$APP_PATH" ]] || die "app not found at ${APP_PATH} after signed Xcode build"
    sign_release_nested_code

    # Xcode injects get-task-allow into a normal local build. Apple Notary
    # rejects that entitlement, so apply the final distribution seal explicitly
    # from the ReleaseLocal entitlement allowlist, matching the other
    # ~/0xbigboss macOS release pipelines.
    codesign --force \
        --sign "$GHOSTTY_CODESIGN_IDENTITY" \
        --options=runtime \
        --timestamp \
        --entitlements "$entitlements_path" \
        "$APP_PATH"

    signing_details="$(codesign -dvvv "$APP_PATH" 2>&1)"
    [[ "$signing_details" == *"TeamIdentifier=${GHOSTTY_DEVELOPMENT_TEAM}"* ]] ||
        die "signed app TeamIdentifier does not match ${GHOSTTY_DEVELOPMENT_TEAM}"
    [[ "$signing_details" == *"flags=0x10000(runtime)"* ]] ||
        die "signed app is missing hardened runtime"
    [[ "$signing_details" == *"Timestamp="* ]] ||
        die "signed app is missing a secure timestamp"

    if ! signed_entitlements="$(codesign -d --entitlements - --xml "$APP_PATH" 2>/dev/null)"; then
        die "cannot extract signed app entitlements"
    fi
    [[ -n "$signed_entitlements" ]] || die "signed app has no readable entitlements"
    printf '%s\n' "$signed_entitlements" | plutil -lint - >/dev/null ||
        die "signed app contains malformed entitlements"
    signed_app_groups="$({
        printf '%s\n' "$signed_entitlements" |
            plutil -extract 'com\.apple\.security\.application-groups' json -o - -
    } 2>/dev/null)" || die "signed app is missing the ReleaseLocal App Group entitlement"
    [[ "$signed_app_groups" == '["H93YRR23HH.com.mitchellh.ghostty.snapshots"]' ]] ||
        die "signed app App Group entitlement is not the exact ReleaseLocal group"
    if printf '%s\n' "$signed_entitlements" |
        plutil -extract 'com\.apple\.security\.get-task-allow' raw -o - - >/dev/null 2>&1; then
        die "signed app contains com.apple.security.get-task-allow"
    fi

    verify_release_code_policy
    codesign --verify --deep --strict --verbose=2 "$APP_PATH"
}

codesign_release_item() {
    local code_path="$1"

    codesign --force \
        --sign "$GHOSTTY_CODESIGN_IDENTITY" \
        --options=runtime \
        --timestamp \
        --preserve-metadata=identifier,entitlements \
        "$code_path"
}

sign_release_nested_code() {
    local code_path

    # Sign raw Mach-O files first, followed by their containing bundles from
    # deepest to shallowest. The outer app is sealed separately with the
    # explicit ReleaseLocal entitlement allowlist.
    while IFS= read -r -d '' code_path; do
        if file -b "$code_path" | grep -q '^Mach-O'; then
            codesign_release_item "$code_path"
        fi
    done < <(find "$APP_PATH/Contents" -type f -print0)

    while IFS= read -r -d '' code_path; do
        codesign_release_item "$code_path"
    done < <(
        find -d "$APP_PATH/Contents" -type d \
            \( -name '*.app' -o -name '*.framework' -o -name '*.plugin' -o -name '*.xpc' \) \
            -print0
    )
}

verify_release_code_policy() {
    local code_path
    local verified_count=0

    while IFS= read -r -d '' code_path; do
        if ! file -b "$code_path" | grep -q '^Mach-O'; then
            continue
        fi

        verify_release_code_item "$code_path"
        verified_count=$((verified_count + 1))
    done < <(find "$APP_PATH/Contents" -type f -print0)

    while IFS= read -r -d '' code_path; do
        verify_release_code_item "$code_path"
        verified_count=$((verified_count + 1))
    done < <(
        find -d "$APP_PATH/Contents" -type d \
            \( -name '*.app' -o -name '*.framework' -o -name '*.plugin' -o -name '*.xpc' \) \
            -print0
    )

    [[ "$verified_count" -gt 0 ]] || die "no nested Mach-O code found to verify"
}

verify_release_code_item() {
    local code_path="$1"
    local signing_details
    local signed_entitlements

    codesign --verify --strict "$code_path"
    signing_details="$(codesign -dvvv "$code_path" 2>&1)"
    [[ "$signing_details" == *"TeamIdentifier=${GHOSTTY_DEVELOPMENT_TEAM}"* ]] ||
        die "nested code has the wrong TeamIdentifier: ${code_path}"
    [[ "$signing_details" == *"flags=0x10000(runtime)"* ]] ||
        die "nested code is missing hardened runtime: ${code_path}"
    [[ "$signing_details" == *"Timestamp="* ]] ||
        die "nested code is missing a secure timestamp: ${code_path}"

    if ! signed_entitlements="$(codesign -d --entitlements - --xml "$code_path" 2>/dev/null)"; then
        die "cannot extract nested code entitlements: ${code_path}"
    fi
    if [[ -n "$signed_entitlements" ]] &&
        ! printf '%s\n' "$signed_entitlements" | plutil -lint - >/dev/null; then
        die "nested code contains malformed entitlements: ${code_path}"
    fi
    if [[ -n "$signed_entitlements" ]] &&
        printf '%s\n' "$signed_entitlements" |
            plutil -extract 'com\.apple\.security\.get-task-allow' raw -o - - >/dev/null 2>&1; then
        die "nested code contains com.apple.security.get-task-allow: ${code_path}"
    fi
}

cleanup_notary_work_dir() {
    if [[ -n "$NOTARY_WORK_DIR" && -d "$NOTARY_WORK_DIR" ]]; then
        rm -rf "$NOTARY_WORK_DIR"
    fi
}

notarize_release_app() {
    local profile="$NOTARY_PROFILE"
    local zip_path
    local submit_json
    local submit_status
    local submit_id
    local assessment

    [[ -n "$profile" ]] || die "notarization enabled without a Keychain profile"
    command -v xcrun >/dev/null 2>&1 || die "xcrun is required for notarization"
    command -v ditto >/dev/null 2>&1 || die "ditto is required for notarization"

    if ! xcrun notarytool history --keychain-profile "$profile" >/dev/null 2>&1; then
        die "notarytool cannot use Keychain profile ${profile}"
    fi

    NOTARY_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ghostty-notary.XXXXXX")"
    trap cleanup_notary_work_dir EXIT
    zip_path="${NOTARY_WORK_DIR}/Ghostty.zip"

    echo "Preparing Ghostty.app for Apple Notary service..."
    ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$zip_path"

    echo "Submitting Ghostty.app to Apple Notary service (profile=${profile})..."
    submit_json="$(
        xcrun notarytool submit "$zip_path" \
            --keychain-profile "$profile" \
            --wait \
            --timeout 30m \
            --output-format json
    )" || die "notarytool submit failed"
    submit_status="$(printf '%s\n' "$submit_json" | plutil -extract status raw -o - -)" ||
        die "notarytool response did not contain a status"
    submit_id="$(printf '%s\n' "$submit_json" | plutil -extract id raw -o - - 2>/dev/null || true)"

    if [[ "$submit_status" != "Accepted" ]]; then
        if [[ -n "$submit_id" ]]; then
            xcrun notarytool log "$submit_id" --keychain-profile "$profile" >&2 || true
        fi
        die "notarytool status is ${submit_status}, expected Accepted"
    fi
    echo "Apple Notary accepted submission ${submit_id}."

    xcrun stapler staple "$APP_PATH"
    xcrun stapler validate "$APP_PATH"
    codesign --verify --deep --strict --verbose=2 -R='notarized' "$APP_PATH"

    assessment="$(spctl -a -vv "$APP_PATH" 2>&1)" || {
        printf '%s\n' "$assessment" >&2
        die "Gatekeeper rejected the notarized app"
    }
    [[ "$assessment" == *": accepted"* ]] || die "Gatekeeper did not report accepted"
    [[ "$assessment" == *"source=Notarized Developer ID"* ]] ||
        die "Gatekeeper did not report Notarized Developer ID"

    NOTARIZED=true
    cleanup_notary_work_dir
    NOTARY_WORK_DIR=""
    trap - EXIT
}

ghostty_gui_is_running() {
    local out

    if command -v osascript >/dev/null 2>&1; then
        out="$(osascript -e "tell application \"System Events\" to (bundle identifier of processes) contains \"${GHOSTTY_BUNDLE_ID}\"" 2>/dev/null || true)"
        if [[ "$out" == "true" ]]; then
            return 0
        fi
    fi

    pgrep -f 'Ghostty\.app/Contents/MacOS/ghostty' >/dev/null 2>&1
}

request_ghostty_gui_quit() {
    command -v osascript >/dev/null 2>&1 || return 1
    osascript \
        -e 'ignoring application responses' \
        -e "tell application id \"${GHOSTTY_BUNDLE_ID}\" to quit" \
        -e 'end ignoring' \
        >/dev/null 2>&1
}

ensure_ghostty_app_quit_before_install() {
    local app_dest="$1"

    ghostty_gui_is_running || return 0
    echo "Ghostty.app is currently running."
    echo "Installation replaces ${app_dest}."
    if ! prompt_yes_no "Quit Ghostty.app gracefully now and continue installation?"; then
        die "quit Ghostty.app and rerun build-local.sh to install"
    fi

    request_ghostty_gui_quit || echo "Could not send the quit request; quit Ghostty.app manually."
    if ghostty_gui_is_running; then
        echo "Finish any Ghostty quit confirmation before continuing."
        if ! prompt_yes_no "Continue after Ghostty.app has fully quit?"; then
            die "installation aborted while Ghostty.app is running"
        fi
        if ghostty_gui_is_running; then
            die "Ghostty.app is still running; finish quitting it and rerun"
        fi
    fi
}

install_app_bundle() {
    local source_app="$1"
    local app_dest="${INSTALL_PREFIX}/Ghostty.app"

    command -v ditto >/dev/null 2>&1 || die "ditto is required"
    ensure_ghostty_app_quit_before_install "$app_dest"

    if path_is_writable_or_creatable "$INSTALL_PREFIX"; then
        rm -rf "$app_dest"
        ditto "$source_app" "$app_dest"
    else
        echo "Installing into ${INSTALL_PREFIX} requires sudo."
        if ! prompt_yes_no "Continue with sudo to install Ghostty.app?"; then
            die "installation aborted before writing ${app_dest}"
        fi
        sudo mkdir -p "$INSTALL_PREFIX"
        sudo rm -rf "$app_dest"
        sudo ditto "$source_app" "$app_dest"
    fi

    codesign --verify --deep --strict --verbose=2 "$app_dest"
    INSTALLED_APP_PATH="$app_dest"
}

if [[ "$MODE" == "release" ]]; then
    # Fail before the expensive Zig/Xcode build if the identity cannot own the
    # fixed ReleaseLocal App Group.
    resolve_signing_configuration
fi

if [[ "$CLEAN" == true ]]; then
    echo "Cleaning ${BUILD_DIR}..."
    rm -rf "$BUILD_DIR"
fi

echo "Building Ghostty.app [${CONFIG_LABEL}]..."
(
    cd "$SCRIPT_DIR"
    zig build "${ZIG_BUILD_ARGS[@]}"
)

if [[ "$MODE" == "release" ]]; then
    sign_release_app
    if [[ "$NOTARIZE" == true ]]; then
        notarize_release_app
    else
        echo "warning: ReleaseLocal is signed but not notarized; macOS 15 App Group data protection is not guaranteed." >&2
        echo "warning: set GHOSTTY_NOTARY_PROFILE or rerun with --notarize to produce the protected dogfood artifact." >&2
    fi
else
    [[ -d "$APP_PATH" ]] || die "app not found at ${APP_PATH}"
fi

if [[ -d "$DSYM_PATH" ]]; then
    mkdir -p "$DSYM_ARCHIVE"
    echo "Archiving dSYM..."
    dwarfdump --uuid "$DSYM_PATH" | while read -r line; do
        UUID="$(echo "$line" | awk '{print $2}')"
        ARCH="$(echo "$line" | grep -oE '\(([^)]+)\)' | tr -d '()')"

        if [[ -n "$UUID" ]]; then
            TARGET_DIR="${DSYM_ARCHIVE}/${UUID}"
            if [[ -d "$TARGET_DIR" ]]; then
                echo "  Replacing existing dSYM for ${UUID} (${ARCH})"
                rm -rf "$TARGET_DIR"
            fi
            mkdir -p "$TARGET_DIR"
            cp -R "$DSYM_PATH" "$TARGET_DIR/"
            cp -p "$BINARY_PATH" "$TARGET_DIR/ghostty"
            echo "  Archived symbol pair: ${UUID} (${ARCH})"
        fi
    done
fi

if [[ "$MODE" == "release" ]]; then
    if prompt_yes_no "Install Ghostty.app into ${INSTALL_PREFIX}?"; then
        install_app_bundle "$APP_PATH"
    elif [[ -r /dev/tty ]]; then
        echo "Installation skipped."
    else
        echo "Installation skipped because no interactive terminal is available."
    fi
fi

echo ""
echo "Build complete!"
echo "  Config:  ${CONFIG_LABEL}"
echo "  App:     ${APP_PATH}"
if [[ -d "$DSYM_PATH" ]]; then
    echo "  dSYM:    ${DSYM_PATH}"
    echo "  Archive: ${DSYM_ARCHIVE}/"
fi
if [[ -n "$INSTALLED_APP_PATH" ]]; then
    echo "  Installed: ${INSTALLED_APP_PATH}"
fi
if [[ "$MODE" == "release" ]]; then
    echo "  Notarized: ${NOTARIZED}"
fi

if [[ "$MODE" == "debug" ]]; then
    echo ""
    echo "Debug build uses a separate bundle ID and is safe to run alongside production Ghostty."
fi

RUN_APP_PATH="${INSTALLED_APP_PATH:-$APP_PATH}"
echo ""
echo "To run: open ${RUN_APP_PATH}"
if [[ "$RUN" == true ]]; then
    echo "Opening ${RUN_APP_PATH}..."
    open "$RUN_APP_PATH"
fi
