#!/bin/bash
# Build Ghostty.app for macOS with symbols and archive dSYM for crash triage.
#
# Usage: ./build-local.sh [--debug] [--clean] [--run]
#
# The default ReleaseLocal build is signed with the personal Developer ID,
# archives its matching dSYM, and offers to install into /Applications.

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
INSTALLED_APP_PATH=""

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

prompt_yes_no() {
    local prompt="$1"
    local reply

    if [[ ! -r /dev/tty ]]; then
        return 1
    fi

    printf '%s [y/N] ' "$prompt" > /dev/tty
    read -r reply < /dev/tty || return 1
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
Usage: ./build-local.sh [--debug] [--clean] [--run]

Options:
  --debug    Build Debug config (separate bundle ID, safe alongside production)
  --clean    Clean the selected build directory before building
  --run      Open the installed app, or the built app if installation is skipped
  -h, --help Show this help

ReleaseLocal builds are signed with a Developer ID and prompt before replacing
/Applications/Ghostty.app. Debug builds remain ad-hoc and are never installed.

Environment:
  GHOSTTY_CODESIGN_IDENTITY  Developer ID Application identity. When unset, the
                             script selects the identity matching the team below.
  GHOSTTY_DEVELOPMENT_TEAM   Apple team ID (default: H93YRR23HH).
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
    BUILD_DIR="${SCRIPT_DIR}/zig-out"
    ZIG_BUILD_ARGS=(-Dxcframework-target=native)
    CONFIG_LABEL="Debug (com.mitchellh.ghostty.debug)"
else
    BUILD_DIR="${SCRIPT_DIR}/macos/build/ReleaseLocal"
    ZIG_BUILD_ARGS=(--release=fast -Dxcframework-target=native)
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

    codesign --verify --deep --strict --verbose=2 "$APP_PATH"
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

if [[ "$CLEAN" == true ]]; then
    echo "Cleaning ${BUILD_DIR}..."
    rm -rf "$BUILD_DIR"
fi

echo "Building Ghostty.app [${CONFIG_LABEL}]..."
(
    cd "$SCRIPT_DIR"
    zig build "${ZIG_BUILD_ARGS[@]}"
)

[[ -d "$APP_PATH" ]] || die "app not found at ${APP_PATH}"
if [[ "$MODE" == "release" ]]; then
    sign_release_app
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
