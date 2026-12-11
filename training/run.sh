#!/usr/bin/env bash
# Lance l'entraînement personnalisé de Whisper (appelé par l'atelier RadWhisper).
#
#   training/run.sh [options de radwhisper_train.py]
#
# Au premier lancement, prépare un environnement Python isolé dans
#   <support>/outils-entrainement/   (~ 3 Go : Python 3.11, PyTorch, transformers…)
# Seuls des logiciels et le modèle Whisper public sont téléchargés :
# aucun enregistrement ni texte ne quitte le Mac.
#
# Variables :
#   RADWHISPER_DIR   dossier de données (défaut : ~/Library/Application Support/RadWhisper)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SUPPORT="${RADWHISPER_DIR:-$HOME/Library/Application Support/RadWhisper}"
TOOLS="$SUPPORT/outils-entrainement"
VENV="$TOOLS/venv"
STAMP="$VENV/.rw-requirements"

say_step() { # message → ligne de progression lue par l'application
  local msg="${1//\"/\\\"}"
  echo "@@RW {\"etape\":\"environnement\",\"message\":\"$msg\"}"
}

mkdir -p "$TOOLS"
export UV_CACHE_DIR="$TOOLS/cache-uv"
export UV_PYTHON_INSTALL_DIR="$TOOLS/python"
export HF_HOME="$TOOLS/huggingface"
export HF_HUB_DISABLE_TELEMETRY=1
export DO_NOT_TRACK=1
export TOKENIZERS_PARALLELISM=false
export PYTORCH_ENABLE_MPS_FALLBACK=1
export PIP_DISABLE_PIP_VERSION_CHECK=1

find_uv() {
  if command -v uv >/dev/null 2>&1; then command -v uv; return; fi
  if [ -x "$TOOLS/uv/uv" ]; then echo "$TOOLS/uv/uv"; return; fi
  if [ -x "$TOOLS/bootstrap/bin/uv" ]; then echo "$TOOLS/bootstrap/bin/uv"; return; fi
  return 1
}

if ! UV="$(find_uv)"; then
  say_step "Installation de l'outil uv…"
  if /usr/bin/python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' 2>/dev/null; then
    /usr/bin/python3 -m venv "$TOOLS/bootstrap"
    "$TOOLS/bootstrap/bin/pip" install --quiet uv
  else
    mkdir -p "$TOOLS/uv"
    curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR="$TOOLS/uv" UV_NO_MODIFY_PATH=1 sh
  fi
  UV="$(find_uv)"
fi

REQ_HASH="$(shasum -a 256 "$HERE/requirements.txt" | cut -d' ' -f1)"
if [ ! -x "$VENV/bin/python" ] || [ "$(cat "$STAMP" 2>/dev/null)" != "$REQ_HASH" ]; then
  say_step "Préparation de l'environnement Python (première fois : 5 à 15 min)…"
  "$UV" python install 3.11
  rm -rf "$VENV"
  "$UV" venv --python 3.11 "$VENV"
  say_step "Installation de PyTorch, transformers et des outils de conversion CoreML…"
  "$UV" pip install --python "$VENV/bin/python" -r "$HERE/requirements.txt"
  echo "$REQ_HASH" > "$STAMP"
fi

say_step "Environnement prêt"
exec "$VENV/bin/python" -u "$HERE/radwhisper_train.py" --support "$SUPPORT" "$@"
