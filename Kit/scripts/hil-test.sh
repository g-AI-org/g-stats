#!/bin/bash
set -euo pipefail

case "${1:-}" in
    "") INSTALL=false ;;
    --install) INSTALL=true ;;
    --status) INSTALL=false ;;
    *) echo "Usage: $0 [--install|--status]" >&2; exit 2 ;;
esac
if [[ $# -gt 1 || $UID -eq 0 ]]; then
    echo "Run $0 [--install] as the logged-in user." >&2
    exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
HIL_DIR="$ROOT/.hil"
SOURCE_COPY="$HIL_DIR/Source"
DERIVED_DATA="${HIL_DERIVED_DATA:-$HIL_DIR/DerivedData}"
BUILD_LOG="${HIL_BUILD_LOG:-$HIL_DIR/xcodebuild.log}"
PROJECT="$SOURCE_COPY/Stats.xcodeproj"
STATE="$ROOT/Kit/scripts/hil-state.py"
LAST_RECEIPT="$HIL_DIR/last-launch.json"
if [[ "${1:-}" == --status ]]; then
    python3 "$STATE" status "$LAST_RECEIPT" "$ROOT"
    exit
fi
PAGE="${HIL_PAGE:-}"
EXPECTED_CONTROLS="${HIL_EXPECT:-}"
if [[ -n "$EXPECTED_CONTROLS" && -z "$PAGE" ]]; then
    echo "Set HIL_PAGE when checking visible controls with HIL_EXPECT." >&2
    exit 2
fi

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
    SELECTED_DEVELOPER_DIR="$(xcode-select -p)"
    if [[ "$SELECTED_DEVELOPER_DIR" == */CommandLineTools ]]; then
        DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
    else
        DEVELOPER_DIR="$SELECTED_DEVELOPER_DIR"
    fi
fi
if [[ ! -x "$DEVELOPER_DIR/usr/bin/xcodebuild" ]]; then
    echo "Full Xcode is required. Set DEVELOPER_DIR to its Contents/Developer directory." >&2
    exit 1
fi
export DEVELOPER_DIR

case "$(uname -m)" in
    arm64|x86_64) ARCH="$(uname -m)" ;;
    *) echo "Unsupported HIL architecture: $(uname -m)" >&2; exit 1 ;;
esac
DESTINATION="${HIL_DESTINATION:-platform=macOS,arch=$ARCH}"

mkdir -p "$HIL_DIR"
LOCK="$HIL_DIR/run.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
    echo "Another build or install is using $HIL_DIR. If it was interrupted, remove $LOCK after it stops." >&2
    exit 1
fi

STAGING=""
APP_PATH=""
REPLACED=false
STARTED=false

cleanup() {
    local status=$?
    trap - EXIT
    if [[ -n "$STAGING" ]]; then
        if ! $STARTED; then
            if $REPLACED && { ! stop_running_apps || ! /bin/mv "$APP_PATH" "$STAGING/failed.app"; }; then
                echo "Could not move the failed build. Preserving $STAGING for recovery." >&2
                STAGING=""
            fi
            if [[ -n "$STAGING" && -d "$STAGING/previous.app" ]]; then
                if /bin/mv "$STAGING/previous.app" "$APP_PATH"; then
                    echo "Restored $APP_PATH." >&2
                    /usr/bin/open "$APP_PATH" || true
                else
                    echo "Could not restore the old app. It is at $STAGING/previous.app." >&2
                    STAGING=""
                fi
            fi
        fi
        if [[ -n "$STAGING" ]]; then /bin/rm -rf "$STAGING"; fi
    fi
    /bin/rm -f "$LOCK/launch.json"
    /bin/rm -f "$LOCK/source-version.json"
    rmdir "$LOCK"
    exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$SOURCE_COPY" "$DERIVED_DATA" "$(dirname "$BUILD_LOG")"
/usr/bin/rsync -ac --delete \
    --exclude='/.git/' \
    --exclude='/.hil/' \
    --exclude='/build/' \
    --exclude='/.agents/' \
    --exclude='/.codex/' \
    --exclude='/.aws/' \
    "$ROOT/" "$SOURCE_COPY/"
SOURCE_ID="$(python3 "$STATE" fingerprint "$ROOT" "$SOURCE_COPY")"
if [[ "$SOURCE_ID" != "$(python3 "$STATE" fingerprint "$ROOT" "$ROOT")" ]]; then
    echo "The working tree changed while taking the build snapshot. Rerun the command." >&2
    exit 1
fi
VERSIONING="${G_AI_VERSIONING_DIR:-$ROOT/../versioning}/cli.mjs"
SOURCE_VERSION="$LOCK/source-version.json"
if [[ -f "$VERSIONING" ]] && command -v node >/dev/null; then
    node "$VERSIONING" "$ROOT" > "$SOURCE_VERSION"
else
    echo "Source version unavailable. Install Node and check out g-ai/versioning beside g-stats to include it."
fi

if ! BUILD_SETTINGS="$(xcodebuild -project "$PROJECT" -scheme Stats -configuration Debug \
    -destination "$DESTINATION" -derivedDataPath "$DERIVED_DATA" -showBuildSettings 2>"$HIL_DIR/build-settings.log")"; then
    echo "Unable to read Debug build settings for the Stats target." >&2
    /usr/bin/tail -n 30 "$HIL_DIR/build-settings.log" >&2
    exit 1
fi

setting() {
    printf '%s\n' "$BUILD_SETTINGS" | /usr/bin/awk -F ' = ' -v key="$1" '
        {
            if ($0 ~ /^Build settings for action /) in_app = ($0 ~ /target Stats:$/)
            if (!in_app) next
            name = $1
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", name)
            if (name == key && !found) { print $2; found = 1 }
        }'
}

BUNDLE_ID="$(setting PRODUCT_BUNDLE_IDENTIFIER)"
EXECUTABLE_NAME="$(setting EXECUTABLE_NAME)"
PRODUCT_NAME="$(setting FULL_PRODUCT_NAME)"
PRODUCT_DIR="$(setting TARGET_BUILD_DIR)"
if [[ -z "$BUNDLE_ID" || -z "$EXECUTABLE_NAME" || "$PRODUCT_NAME" != *.app || -z "$PRODUCT_DIR" ]]; then
    echo "Could not resolve the Stats app bundle from the Debug build settings." >&2
    exit 1
fi

bundle_id() {
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null
}

running_apps() {
    local processes pid executable bundle
    processes="$(/bin/ps -x -U "$UID" -o pid=,comm=)" || return
    while read -r pid executable; do
        [[ "$executable" == *.app/Contents/MacOS/"$EXECUTABLE_NAME" ]] || continue
        bundle="${executable%/Contents/MacOS/*}"
        [[ "$(bundle_id "$bundle")" == "$BUNDLE_ID" ]] || continue
        printf '%s\t%s\n' "$pid" "$executable"
    done <<< "$processes"
}

stop_running_apps() {
    local apps pid attempt
    apps="$(running_apps)" || return
    [[ -n "$apps" ]] || return 0
    echo "Stopping the running $BUNDLE_ID instance."
    while IFS=$'\t' read -r pid _; do
        kill -TERM "$pid" 2>/dev/null || true
    done <<< "$apps"

    for ((attempt = 0; attempt < 40; attempt++)); do
        apps="$(running_apps)" || return
        [[ -n "$apps" ]] || return 0
        /bin/sleep 0.25
    done
    echo "The previous $BUNDLE_ID process did not exit." >&2
    return 1
}

if ! xcodebuild -quiet -project "$PROJECT" -scheme Stats -configuration Debug \
    -destination "$DESTINATION" -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGNING_ALLOWED=NO ENABLE_USER_SCRIPT_SANDBOXING=NO build 2>&1 | /usr/bin/tee "$BUILD_LOG"; then
    echo "Build failed. Full output: $BUILD_LOG" >&2
    exit 1
fi

BUILT_APP="$PRODUCT_DIR/$PRODUCT_NAME"
if [[ ! -x "$BUILT_APP/Contents/MacOS/$EXECUTABLE_NAME" || "$(bundle_id "$BUILT_APP")" != "$BUNDLE_ID" ]]; then
    echo "Expected a complete $BUNDLE_ID bundle at $BUILT_APP." >&2
    exit 1
fi

if $INSTALL; then
    DESTINATION_DIR="/Applications"
else
    DESTINATION_DIR="$HIL_DIR/Run"
    mkdir -p "$DESTINATION_DIR"
fi
APP_PATH="$DESTINATION_DIR/$PRODUCT_NAME"
if [[ -L "$APP_PATH" ]] || { [[ -e "$APP_PATH" ]] && [[ "$(bundle_id "$APP_PATH")" != "$BUNDLE_ID" ]]; }; then
    echo "Refusing to replace an unrelated app or symlink at $APP_PATH." >&2
    exit 1
fi

STAGING="$(/usr/bin/mktemp -d "$DESTINATION_DIR/.g-stats-install.XXXXXX")"
/usr/bin/ditto "$BUILT_APP" "$STAGING/$PRODUCT_NAME"
LAUNCH_ID="$(/usr/bin/uuidgen)"
PLIST="$STAGING/$PRODUCT_NAME/Contents/Info.plist"
/usr/bin/plutil -insert GStatsHILLaunch -string "$LAUNCH_ID" "$PLIST"
/usr/bin/plutil -insert GStatsHILSource -string "$SOURCE_ID" "$PLIST"
if [[ -s "$SOURCE_VERSION" ]]; then
    python3 "$STATE" stamp-version "$PLIST" "$SOURCE_VERSION"
fi
/usr/bin/codesign --force --deep --sign - "$STAGING/$PRODUCT_NAME"
/usr/bin/codesign --verify --deep --strict "$STAGING/$PRODUCT_NAME"

RECEIPT="$LOCK/launch.json"
stop_running_apps
if [[ -e "$APP_PATH" ]]; then
    /bin/mv "$APP_PATH" "$STAGING/previous.app"
fi
/bin/mv "$STAGING/$PRODUCT_NAME" "$APP_PATH"
REPLACED=true
OPEN_ARGS=(--hil-receipt "$RECEIPT")
if [[ -n "$PAGE" ]]; then OPEN_ARGS+=(--hil-page "$PAGE"); fi
/usr/bin/open -n "$APP_PATH" --args "${OPEN_ARGS[@]}"

EXPECTED_EXECUTABLE="$APP_PATH/Contents/MacOS/$EXECUTABLE_NAME"
find_launched_pid() {
    local apps
    apps="$(running_apps)" || return
    printf '%s\n' "$apps" | /usr/bin/awk -F '\t' -v path="$EXPECTED_EXECUTABLE" '$2 == path { print $1; exit }'
}

PID=""
for ((attempt = 0; attempt < 80; attempt++)); do
    PID="$(find_launched_pid)"
    if [[ -n "$PID" && -s "$RECEIPT" ]]; then
        break
    fi
    /bin/sleep 0.25
done

if [[ -z "$PID" || ! -s "$RECEIPT" ]]; then
    echo "The new app did not report readiness at $APP_PATH. Build log: $BUILD_LOG" >&2
    exit 1
fi

python3 "$STATE" verify "$RECEIPT" "$LAUNCH_ID" "$SOURCE_ID" "$PID" "$APP_PATH" "" "" --identity-only
STARTED=true
/bin/cp "$RECEIPT" "$LAST_RECEIPT"
echo "Running $BUNDLE_ID (PID $PID) from $APP_PATH"
echo "Build log: $BUILD_LOG"
if [[ -n "$PAGE" ]]; then
    python3 "$STATE" verify "$LAST_RECEIPT" "$LAUNCH_ID" "$SOURCE_ID" "$PID" "$APP_PATH" "$PAGE" "$EXPECTED_CONTROLS"
fi
if $INSTALL; then
    "$EXPECTED_EXECUTABLE" --register-local-login
fi
