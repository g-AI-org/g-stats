#!/bin/sh
set -eu

if [ -n "${SM_SYSTEM_MANAGER_DIR:-}" ]; then
  rust_root="$SM_SYSTEM_MANAGER_DIR"
elif [ -f "${SRCROOT}/../system-manager/Cargo.toml" ]; then
  rust_root="${SRCROOT}/../system-manager"
elif [ -f "${SRCROOT}/../../../system-manager/Cargo.toml" ]; then
  # The g-stats HIL workflow mirrors this checkout into .hil/Source.
  rust_root="${SRCROOT}/../../../system-manager"
else
  echo "error: set SM_SYSTEM_MANAGER_DIR or place system-manager beside system-manager-macos" >&2
  exit 1
fi
rust_root="$(cd "$rust_root" && pwd)"

rust_arch="${CURRENT_ARCH:-}"
if [ -z "$rust_arch" ] || [ "$rust_arch" = "undefined_arch" ]; then
  rust_arch="${ARCHS:-${NATIVE_ARCH_ACTUAL:-$(uname -m)}}"
fi
case "$rust_arch" in
  arm64|aarch64) rust_target="aarch64-apple-darwin" ;;
  x86_64) rust_target="x86_64-apple-darwin" ;;
  *) echo "error: unsupported System Manager Rust bridge architecture: $rust_arch" >&2; exit 1 ;;
esac

cargo build --frozen --manifest-path "$rust_root/Cargo.toml" --target "$rust_target" --bin system-manager-bridge
helper="$rust_root/target/$rust_target/debug/system-manager-bridge"
destination="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/system-manager-bridge"
mkdir -p "$(dirname "$destination")"
cp "$helper" "$destination"
chmod 755 "$destination"
