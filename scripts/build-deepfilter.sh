#!/usr/bin/env bash
# Compile DeepFilterNet 3 (bibliothèque C « libdf », code Rust officiel) et
# prépare le modèle, dans build/deepfilter/ :
#   libdf.dylib  DeepFilterNet3_onnx.tar.gz  LICENSE-MIT  LICENSE-APACHE
#
# Résultat mis en cache par version (~/Library/Caches/radwhisper-deepfilter) :
# seule la première compilation est longue (quelques minutes).
# Rust est installé par rustup (profil minimal) s'il est absent.
set -euo pipefail
cd "$(dirname "$0")/.."

DFN_REPO="https://github.com/Rikorose/DeepFilterNet.git"
DFN_COMMIT="7b14b895fe7fc42cab72b4a4c1e49c982bd6404b"
OUT="build/deepfilter"
CACHE="${DEEPFILTER_CACHE:-$HOME/Library/Caches/radwhisper-deepfilter}/$DFN_COMMIT"
FILES=(libdf.dylib DeepFilterNet3_onnx.tar.gz LICENSE-MIT LICENSE-APACHE)

copy_out() {
  rm -rf "$OUT" && mkdir -p "$OUT"
  for f in "${FILES[@]}"; do cp "$CACHE/$f" "$OUT/"; done
  echo "✓ DeepFilterNet : $OUT ($(du -sh "$OUT" | cut -f1))"
}

if [ -f "$CACHE/libdf.dylib" ] && [ -f "$CACHE/DeepFilterNet3_onnx.tar.gz" ]; then
  copy_out
  exit 0
fi

if ! command -v cargo >/dev/null 2>&1; then
  [ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
fi
if ! command -v cargo >/dev/null 2>&1; then
  echo "▸ Installation de Rust (rustup, profil minimal)…"
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --no-modify-path
  . "$HOME/.cargo/env"
fi

SRC="$(mktemp -d)/DeepFilterNet"
echo "▸ Sources DeepFilterNet ($DFN_COMMIT)…"
git init -q "$SRC"
git -C "$SRC" remote add origin "$DFN_REPO"
git -C "$SRC" fetch -q --depth 1 origin "$DFN_COMMIT"
git -C "$SRC" checkout -q FETCH_HEAD

echo "▸ Compilation de libdf (Rust, release)…"
( cd "$SRC" && MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --release --locked -p deep_filter \
    --no-default-features --features capi )

mkdir -p "$CACHE"
cp "$SRC/target/release/libdf.dylib" "$CACHE/libdf.dylib"
install_name_tool -id "@rpath/libdf.dylib" "$CACHE/libdf.dylib"
cp "$SRC/models/DeepFilterNet3_onnx.tar.gz" "$CACHE/"
cp "$SRC/LICENSE-MIT" "$SRC/LICENSE-APACHE" "$CACHE/"
rm -rf "$(dirname "$SRC")"
copy_out
