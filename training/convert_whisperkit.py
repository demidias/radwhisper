#!/usr/bin/env python3
"""Conversion d'un modèle Whisper (format Hugging Face, dossier local) en
modèles CoreML pour WhisperKit, via whisperkittools.

    python convert_whisperkit.py --hf <dossier HF> --out <dossier de sortie>

Résultat : <out>/<nom du dossier HF>/{AudioEncoder,TextDecoder,MelSpectrogram}.mlmodelc

whisperkittools compile les .mlpackage avec `xcrun coremlcompiler`, qui
n'existe qu'avec Xcode. Sans Xcode, on compile avec CoreML lui-même
(coremltools → MLModel.compileModel), ce qui donne le même .mlmodelc.
"""
import argparse
import os
import shutil
import subprocess
import sys


def compile_mlpackage(mlpackage_path: str, output_dir: str, final_name: str) -> str:
    target = os.path.join(output_dir, f"{final_name}.mlmodelc")
    if os.path.exists(target):
        shutil.rmtree(target)
    print(f"[conversion] compilation de {os.path.basename(mlpackage_path)}", flush=True)
    with open(os.devnull, "w") as devnull:
        rc = subprocess.call(
            ["xcrun", "--find", "coremlcompiler"], stdout=devnull, stderr=devnull)
    if rc == 0:
        rc = subprocess.call(["xcrun", "coremlcompiler", "compile", mlpackage_path, output_dir])
        compiled = os.path.join(
            output_dir, os.path.basename(os.path.splitext(mlpackage_path)[0]) + ".mlmodelc")
        if rc == 0 and os.path.exists(compiled):
            shutil.move(compiled, target)
            return target
    # Repli sans Xcode : compilation par le framework CoreML
    import coremltools as ct
    compiled = ct.models.utils.compile_model(mlpackage_path)
    shutil.move(str(compiled), target)
    return target


def recover(out: str, folder: str, model: str) -> bool:
    """Modèle compilé ailleurs ou laissé en .mlpackage : le ranger / le compiler."""
    found_c, found_p = [], []
    for root, dirs, _ in os.walk(out):
        for d in dirs:
            if d.startswith(model) and "ContextPrefill" not in d:
                if d.endswith(".mlmodelc"):
                    found_c.append(os.path.join(root, d))
                elif d.endswith(".mlpackage"):
                    found_p.append(os.path.join(root, d))
    target = os.path.join(folder, f"{model}.mlmodelc")
    if found_c:
        print(f"[conversion] {model} trouvé dans {found_c[0]}", flush=True)
        shutil.move(found_c[0], target)
        return True
    if found_p:
        print(f"[conversion] {model} non compilé : compilation de {found_p[0]}", flush=True)
        try:
            compile_mlpackage(found_p[0], folder, model)
            return os.path.exists(target)
        except Exception as e:  # noqa: BLE001
            print(f"[conversion] compilation impossible : {e}", flush=True)
    return False


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--hf", required=True)
    p.add_argument("--out", required=True)
    a = p.parse_args()

    hf = os.path.abspath(a.hf)
    out = os.path.abspath(a.out)
    os.makedirs(out, exist_ok=True)

    from argmaxtools import test_utils
    test_utils._compile_coreml_model = compile_mlpackage

    # whisperkittools nomme le dossier de sortie d'après --model-version :
    # on lui passe un chemin relatif pour obtenir <out>/<nom>.
    os.chdir(os.path.dirname(hf))
    name = os.path.basename(hf)
    sys.argv = ["whisperkit-generate-model", "--model-version", name, "--output-dir", out]
    from scripts import generate_model
    generate_model.cli()

    folder = os.path.join(out, name)
    os.makedirs(folder, exist_ok=True)
    missing = [m for m in ("AudioEncoder", "TextDecoder", "MelSpectrogram")
               if not os.path.exists(os.path.join(folder, f"{m}.mlmodelc"))]
    for m in list(missing):
        if recover(out, folder, m):
            missing.remove(m)
    if missing:
        print(f"[conversion] ÉCHEC, modèles manquants : {', '.join(missing)}", flush=True)
        print("[conversion] contenu du dossier de sortie :", flush=True)
        for root, dirs, files in os.walk(out):
            depth = root[len(out):].count(os.sep)
            if depth > 3:
                continue
            for d in dirs:
                print(f"  {os.path.relpath(os.path.join(root, d), out)}/", flush=True)
            for f in files[:20]:
                print(f"  {os.path.relpath(os.path.join(root, f), out)}", flush=True)
        sys.exit(1)
    print(f"[conversion] OK {folder}", flush=True)


if __name__ == "__main__":
    main()
