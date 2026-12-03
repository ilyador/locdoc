#!/bin/bash
# Xcode builds each requested architecture for its actual SDK.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH"
export CARGO_TARGET_DIR="$PROJECT_TEMP_DIR/locdoc-rust"
profile=dev
if [[ "$CONFIGURATION" != Debug ]]; then
    profile=release
fi
slices=()
for arch in $ARCHS; do
    case "$PLATFORM_NAME/$arch" in
        iphoneos/arm64) target=aarch64-apple-ios ;;
        iphonesimulator/arm64) target=aarch64-apple-ios-sim ;;
        iphonesimulator/x86_64) target=x86_64-apple-ios ;;
        *) echo "Unsupported target $PLATFORM_NAME/$arch" >&2; exit 1 ;;
    esac
    cargo build --locked --target "$target" --profile "$profile"
    slices+=("$CARGO_TARGET_DIR/$target/${profile/dev/debug}/liblocdoc_replica.a")
done
xcrun lipo -create "${slices[@]}" -output "$BUILT_PRODUCTS_DIR/liblocdoc_replica.a"
