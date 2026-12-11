#!/usr/bin/env bash
# Construit dist/RadWhisper.app (+ dist/radwhisper-cli) en mode release.
#
#   ./scripts/build-app.sh
#   SIGN_IDENTITY="RadWhisper Dev" ./scripts/build-app.sh   # certificat local stable
#
# Sans SIGN_IDENTITY, l'app est signée « ad hoc » : macOS redemandera les
# autorisations (Accessibilité, Micro…) après chaque recompilation.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION:-0.1.0}"
BUILD="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
IDENTITY="${SIGN_IDENTITY:--}"

echo "▸ Compilation (release)…"
swift build -c release --arch arm64 --product RadWhisper
swift build -c release --arch arm64 --product radwhisper-cli
BIN="$(swift build -c release --arch arm64 --show-bin-path)"

APP="dist/RadWhisper.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/RadWhisper" "$APP/Contents/MacOS/RadWhisper"
cp -R Defaults "$APP/Contents/Resources/Defaults"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Scripts d'entraînement (l'environnement Python est installé au 1er usage)
mkdir -p "$APP/Contents/Resources/training"
cp training/run.sh training/requirements.txt training/*.py "$APP/Contents/Resources/training/"
# DeepFilterNet (réduction du bruit par IA) : facultatif, SANS_DEEPFILTER=1 pour l'omettre
rm -rf dist/deepfilter
if [ -z "${SANS_DEEPFILTER:-}" ]; then
  if ./scripts/build-deepfilter.sh; then
    mkdir -p "$APP/Contents/Frameworks" "$APP/Contents/Resources/deepfilter" dist/deepfilter
    cp build/deepfilter/libdf.dylib "$APP/Contents/Frameworks/"
    cp build/deepfilter/DeepFilterNet3_onnx.tar.gz build/deepfilter/LICENSE-* "$APP/Contents/Resources/deepfilter/"
    # Pour radwhisper-cli (cherche ./deepfilter/ à côté de l'exécutable)
    cp build/deepfilter/* dist/deepfilter/
  else
    echo "⚠︎ DeepFilterNet non compilé : l'option « IA — DeepFilterNet » sera absente"
  fi
fi
# Ressources SwiftPM éventuelles des dépendances
find "$BIN" -maxdepth 1 -name "*.bundle" -exec cp -R {} "$APP/Contents/Resources/" \;
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" Resources/Info.plist > "$APP/Contents/Info.plist"
cp "$BIN/radwhisper-cli" dist/radwhisper-cli

echo "▸ Signature (${IDENTITY})…"
if [ -f "$APP/Contents/Frameworks/libdf.dylib" ]; then
  codesign --force --sign "$IDENTITY" "$APP/Contents/Frameworks/libdf.dylib"
  codesign --force --sign "$IDENTITY" dist/deepfilter/libdf.dylib
fi
codesign --force --sign "$IDENTITY" --identifier fr.radwhisper.cli dist/radwhisper-cli
codesign --force --deep --sign "$IDENTITY" --identifier fr.radwhisper.app "$APP"
codesign --verify --verbose=1 "$APP"

echo "✓ $APP ($(du -sh "$APP" | cut -f1))"
echo "  Installer :  cp -R $APP /Applications/ && open /Applications/RadWhisper.app"
