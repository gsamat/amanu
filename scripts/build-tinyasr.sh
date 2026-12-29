#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
rev=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
out="$PWD/.build/tinyasr"
src="$out/source"

# Fetch only the library. Model packs are verified and downloaded on demand.
if [[ ! -d "$src/.git" ]]; then
    git init -q "$src"
    git -C "$src" remote add origin https://github.com/dkaraush/tinyasr.git
    git -C "$src" sparse-checkout set src include
fi
if ! git -C "$src" cat-file -e "$rev^{commit}" 2>/dev/null; then
    git -C "$src" fetch --filter=blob:none --depth=1 origin "$rev"
fi
git -C "$src" checkout --detach "$rev"
git -C "$src" diff --exit-code HEAD -- Cargo.toml src include

export MACOSX_DEPLOYMENT_TARGET=${AMANU_MINIMUM_MACOS:-14.2}
libs=()
for target in aarch64-apple-darwin x86_64-apple-darwin; do
    cargo build --offline --release --features c-api --manifest-path "$src/Cargo.toml" \
        --target-dir "$src/target" --target "$target"
    libs+=("$src/target/$target/release/libtinyasr.a")
done
lipo -create "${libs[@]}" -output "$out/libtinyasr.a"
