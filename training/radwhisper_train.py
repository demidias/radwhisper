#!/usr/bin/env python3
"""Entraînement personnalisé de Whisper sur les échantillons de l'atelier.

Étapes : préparation → modèle de base → évaluation initiale → entraînement
(LoRA) → évaluation finale → fusion → conversion CoreML → installation.

Tout se passe sur le Mac (GPU Apple via PyTorch MPS). Les enregistrements
ne sont jamais envoyés ailleurs ; seul le modèle public de départ est
téléchargé depuis Hugging Face la première fois.

La progression est écrite sur la sortie standard en lignes
    @@RW {"etape": "...", "progression": 0.42, "message": "..."}
que l'application affiche. La dernière est {"etape": "termine", "resultat": {...}}.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import unicodedata
import wave
from pathlib import Path

HERE = Path(__file__).resolve().parent
CHILD: subprocess.Popen | None = None


# ───────────────────────── Progression ─────────────────────────

def emit(etape: str, progression: float | None = None, message: str | None = None, **extra) -> None:
    d: dict = {"etape": etape}
    if progression is not None:
        d["progression"] = round(max(0.0, min(1.0, float(progression))), 4)
    if message:
        d["message"] = message
    d.update(extra)
    print("@@RW " + json.dumps(d, ensure_ascii=False), flush=True)


def fail(message: str) -> None:
    emit("erreur", message=message)
    sys.exit(1)


def on_term(signum, frame):  # annulation depuis l'application
    if CHILD and CHILD.poll() is None:
        CHILD.terminate()
    emit("annule", message="Entraînement annulé")
    sys.exit(130)


# ───────────────────────── Données ─────────────────────────

def read_wav(path: Path):
    import numpy as np
    with wave.open(str(path), "rb") as w:
        if w.getsampwidth() != 2 or w.getframerate() != 16000:
            return None
        n_ch = w.getnchannels()
        data = np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").astype("float32") / 32768.0
    if n_ch > 1:
        data = data.reshape(-1, n_ch).mean(axis=1)
    return data


def load_samples(data_dir: Path) -> list[dict]:
    out = []
    for meta_path in sorted((data_dir / "echantillons").glob("*.json")):
        try:
            meta = json.loads(meta_path.read_text("utf-8"))
        except (OSError, ValueError):
            continue
        wav = meta_path.with_suffix(".wav")
        text = (meta.get("texteCible") or "").strip()
        duration = float(meta.get("duree") or 0)
        if not wav.exists() or not text or duration > 29.5:
            continue
        out.append({"id": str(meta.get("id") or meta_path.stem), "wav": wav, "text": text,
                    "duree": duration, "source": meta.get("source", "")})
    return out


def split(samples: list[dict], eval_fraction: float) -> tuple[list[dict], list[dict]]:
    """Partage déterministe : ~10 % des exemples servent uniquement à mesurer."""
    ranked = sorted(samples, key=lambda s: hashlib.sha1(s["id"].encode()).hexdigest())
    n_eval = min(60, max(2, round(len(samples) * eval_fraction)))
    eval_ids = {s["id"] for s in ranked[:n_eval]}
    return ([s for s in samples if s["id"] not in eval_ids],
            [s for s in samples if s["id"] in eval_ids])


# ───────────────────────── Mesure (WER) ─────────────────────────

# Commandes de ponctuation dictées : retirées des deux côtés pour juger le
# vocabulaire médical, pas la façon d'écrire « virgule » ou « , » (le
# post-traitement de RadWhisper gère les deux).
COMMANDS = [
    "points de suspension", "point d'interrogation", "point d'exclamation", "point virgule",
    "deux points", "ouvrez la parenthèse", "fermez la parenthèse", "ouvrez les guillemets",
    "fermez les guillemets", "barre oblique", "nouveau paragraphe", "à la ligne",
    "virgule", "point", "tiret",
]


def normalize(text: str) -> str:
    t = unicodedata.normalize("NFC", text.lower()).replace("’", "'").replace("-", " ")
    t = re.sub(r"[^\w']+", " ", t)
    t = t.replace("'", "' ")
    return " ".join(t.split())


_COMMAND_RX = re.compile(
    r"(?<!\S)(?:" + "|".join(re.escape(normalize(c)) for c in COMMANDS) + r")(?!\S)")


def words(text: str, content_only: bool) -> list[str]:
    t = normalize(text)
    if content_only:
        t = _COMMAND_RX.sub(" ", t)
    return t.split()


def edit_distance(a: list[str], b: list[str]) -> int:
    prev = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        cur = [i] + [0] * len(b)
        for j, y in enumerate(b, 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x != y))
        prev = cur
    return prev[-1]


def wer(refs: list[str], hyps: list[str], content_only: bool) -> float:
    errors = total = 0
    for r, h in zip(refs, hyps):
        rw, hw = words(r, content_only), words(h, content_only)
        errors += edit_distance(rw, hw)
        total += len(rw)
    return errors / max(1, total)


# ───────────────────────── Principal ─────────────────────────

def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--support", required=True, help="dossier de données RadWhisper")
    p.add_argument("--base", default="openai/whisper-large-v3-turbo", help="modèle de départ (Hugging Face)")
    p.add_argument("--epochs", type=float, default=0, help="passes sur les données (0 = automatique)")
    p.add_argument("--lr", type=float, default=3e-4)
    p.add_argument("--batch", type=int, default=4)
    p.add_argument("--rank", type=int, default=32, help="rang LoRA")
    p.add_argument("--min-echantillons", type=int, default=30)
    p.add_argument("--eval-fraction", type=float, default=0.1)
    p.add_argument("--nom", default=None, help="nom du modèle installé (défaut : perso-AAAAMMJJ-HHMM)")
    p.add_argument("--installer-toujours", action="store_true",
                   help="installer même si la mesure ne montre pas d'amélioration")
    p.add_argument("--sans-conversion", action="store_true", help="s'arrêter après l'évaluation")
    p.add_argument("--max-steps", type=int, default=0, help="limite d'étapes (tests)")
    a = p.parse_args()

    global CHILD
    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)
    t_start = time.time()

    support = Path(a.support)
    data_dir = support / "entrainement"
    models_dir = support / "models"
    work = support / "outils-entrainement" / "travail"
    name = a.nom or "perso-" + dt.datetime.now().strftime("%Y%m%d-%H%M")

    # 1. Préparation ------------------------------------------------------
    emit("preparation", 0, "Lecture des échantillons…")
    samples = load_samples(data_dir)
    if len(samples) < a.min_echantillons:
        fail(f"{len(samples)} échantillons utilisables : il en faut au moins {a.min_echantillons}. "
             "Continuez la lecture ou la dictée dans l'atelier.")
    train_set, eval_set = split(samples, a.eval_fraction)
    total_audio = sum(s["duree"] for s in samples)
    emit("preparation", 1, f"{len(train_set)} échantillons d'entraînement, {len(eval_set)} de contrôle "
         f"({total_audio / 60:.0f} min d'audio)")

    import numpy as np
    import torch
    from transformers import WhisperForConditionalGeneration, WhisperProcessor
    from peft import LoraConfig, get_peft_model

    torch.manual_seed(0)
    device = "mps" if torch.backends.mps.is_available() else "cpu"

    # 2. Modèle de base ---------------------------------------------------
    emit("modele", 0, f"Chargement de {a.base} (téléchargé la première fois)…")

    def from_pretrained(cls, **kw):
        try:
            return cls.from_pretrained(a.base, local_files_only=True, **kw)
        except OSError:
            return cls.from_pretrained(a.base, **kw)

    processor = from_pretrained(WhisperProcessor)
    processor.tokenizer.set_prefix_tokens(language="french", task="transcribe", predict_timestamps=False)
    model = from_pretrained(WhisperForConditionalGeneration, torch_dtype=torch.float32,
                            attn_implementation="sdpa")
    model.config.use_cache = False
    model.generation_config.forced_decoder_ids = None
    model.config.forced_decoder_ids = None
    # SpecAugment léger : le modèle ne doit pas apprendre les enregistrements par cœur
    model.config.apply_spec_augment = True
    model.config.mask_time_prob = 0.05
    model.config.mask_feature_prob = 0.0
    model.gradient_checkpointing_enable(gradient_checkpointing_kwargs={"use_reentrant": False})
    lora = LoraConfig(r=a.rank, lora_alpha=2 * a.rank, lora_dropout=0.05, bias="none",
                      target_modules=["q_proj", "k_proj", "v_proj", "out_proj"])
    model = get_peft_model(model, lora)
    model.to(device)
    n_train_params = sum(p.numel() for p in model.parameters() if p.requires_grad)
    emit("modele", 1, f"Modèle prêt sur {device.upper()} ({n_train_params / 1e6:.1f} M paramètres ajustables)")

    audio_cache: dict[str, np.ndarray] = {}

    def audio(s):
        if s["id"] not in audio_cache:
            x = read_wav(s["wav"])
            audio_cache[s["id"]] = x if x is not None else np.zeros(16000, dtype="float32")
        return audio_cache[s["id"]]

    def features(batch):
        f = processor.feature_extractor([audio(s) for s in batch], sampling_rate=16000,
                                        return_tensors="pt").input_features
        return f.to(device)

    sot = model.config.decoder_start_token_id

    def labels(batch):
        seqs = []
        for s in batch:
            ids = processor.tokenizer(" " + s["text"]).input_ids
            if ids and ids[0] == sot:
                ids = ids[1:]
            seqs.append(ids[:440])
        n = max(len(x) for x in seqs)
        return torch.tensor([x + [-100] * (n - len(x)) for x in seqs], device=device)

    def transcribe(subset, stage, p0, p1, adapter: bool):
        model.eval()
        hyps = []
        bs = max(1, a.batch)
        for i in range(0, len(subset), bs):
            chunk = subset[i:i + bs]
            with torch.no_grad():
                kw = dict(input_features=features(chunk), language="fr", task="transcribe",
                          max_new_tokens=220, num_beams=1, use_cache=True)
                if adapter:
                    out = model.generate(**kw)
                else:
                    with model.disable_adapter():
                        out = model.generate(**kw)
            hyps += processor.batch_decode(out, skip_special_tokens=True)
            done = min(len(subset), i + bs)
            emit(stage, p0 + (p1 - p0) * done / len(subset), f"Transcription des contrôles {done}/{len(subset)}")
        return [h.strip() for h in hyps]

    refs = [s["text"] for s in eval_set]

    # 3. Évaluation initiale ----------------------------------------------
    emit("evaluation_initiale", 0, "Mesure du modèle actuel…")
    base_hyps = transcribe(eval_set, "evaluation_initiale", 0, 1, adapter=False)
    base_wer = wer(refs, base_hyps, content_only=True)
    base_wer_raw = wer(refs, base_hyps, content_only=False)
    emit("evaluation_initiale", 1, f"Erreurs du modèle actuel : {base_wer * 100:.1f} % des mots",
         wer=base_wer)

    # 4. Entraînement -----------------------------------------------------
    epochs = a.epochs or (5 if len(train_set) < 100 else 4 if len(train_set) < 300 else 3)
    steps_per_epoch = math.ceil(len(train_set) / a.batch)
    total_steps = max(1, int(steps_per_epoch * epochs))
    if a.max_steps:
        total_steps = min(total_steps, a.max_steps)
    warmup = max(1, int(total_steps * 0.1))
    params = [p for p in model.parameters() if p.requires_grad]
    opt = torch.optim.AdamW(params, lr=a.lr, weight_decay=0.01)
    sched = torch.optim.lr_scheduler.LambdaLR(
        opt, lambda s: (s + 1) / warmup if s < warmup else max(0.0, (total_steps - s) / max(1, total_steps - warmup)))

    emit("entrainement", 0, f"{epochs:g} passes, {total_steps} étapes")
    rng = np.random.default_rng(0)
    step = 0
    losses: list[float] = []
    t0 = time.time()
    model.train()
    while step < total_steps:
        order = rng.permutation(len(train_set))
        for i in range(0, len(order), a.batch):
            if step >= total_steps:
                break
            batch = [train_set[j] for j in order[i:i + a.batch]]
            loss = model(input_features=features(batch), labels=labels(batch)).loss
            loss.backward()
            torch.nn.utils.clip_grad_norm_(params, 1.0)
            opt.step()
            sched.step()
            opt.zero_grad(set_to_none=True)
            step += 1
            losses.append(float(loss.detach().cpu()))
            if device == "mps" and step % 20 == 0:
                torch.mps.empty_cache()
            elapsed = time.time() - t0
            remaining = elapsed / step * (total_steps - step)
            avg = sum(losses[-20:]) / len(losses[-20:])
            emit("entrainement", step / total_steps,
                 f"Étape {step}/{total_steps} · perte {avg:.3f} · reste ≈ {remaining / 60:.0f} min",
                 perte=avg)
    model.config.use_cache = True

    # 5. Évaluation finale ------------------------------------------------
    emit("evaluation_finale", 0, "Mesure du modèle personnalisé…")
    new_hyps = transcribe(eval_set, "evaluation_finale", 0, 1, adapter=True)
    new_wer = wer(refs, new_hyps, content_only=True)
    new_wer_raw = wer(refs, new_hyps, content_only=False)
    emit("evaluation_finale", 1, f"Erreurs du modèle personnalisé : {new_wer * 100:.1f} % des mots",
         wer=new_wer)

    improved = new_wer < base_wer or (new_wer == base_wer and new_wer_raw < base_wer_raw)
    examples = [{"attendu": r, "avant": b, "apres": n}
                for r, b, n in zip(refs, base_hyps, new_hyps) if b != n][:8]
    result = {
        "nom": name, "base": a.base, "date": dt.datetime.now().isoformat(timespec="seconds"),
        "echantillons_entrainement": len(train_set), "echantillons_controle": len(eval_set),
        "minutes_audio": round(total_audio / 60, 1), "passes": epochs, "etapes": total_steps,
        "wer_avant": round(base_wer, 4), "wer_apres": round(new_wer, 4),
        "wer_brut_avant": round(base_wer_raw, 4), "wer_brut_apres": round(new_wer_raw, 4),
        "ameliore": improved, "installe": False, "exemples": examples,
    }

    if a.sans_conversion or not (improved or a.installer_toujours):
        result["duree_min"] = round((time.time() - t_start) / 60, 1)
        if not improved:
            result["message"] = "Le modèle personnalisé n'est pas meilleur : il n'a pas été installé."
        emit("termine", 1, result.get("message", "Terminé"), resultat=result)
        return

    # 6. Fusion -----------------------------------------------------------
    emit("fusion", 0, "Fusion des poids…")
    model = model.merge_and_unload()
    model.config.apply_spec_augment = False
    model.to("cpu")
    if device == "mps":
        torch.mps.empty_cache()
    hf_dir = work / "fusion"
    shutil.rmtree(hf_dir, ignore_errors=True)
    hf_dir.mkdir(parents=True)
    model.save_pretrained(hf_dir, safe_serialization=True)
    # Tokenizer d'origine (sans les préfixes réglés pour l'entraînement)
    from_pretrained(WhisperProcessor).save_pretrained(hf_dir)
    from transformers import WhisperTokenizerFast
    from_pretrained(WhisperTokenizerFast).save_pretrained(hf_dir)  # tokenizer.json pour WhisperKit
    if not (hf_dir / "tokenizer.json").exists():
        fail("tokenizer.json absent après la fusion.")
    del model
    emit("fusion", 1, "Poids fusionnés")

    # 7. Conversion CoreML ------------------------------------------------
    emit("conversion", 0, "Conversion pour la puce Apple (CoreML)…")
    coreml_dir = work / "coreml"
    shutil.rmtree(coreml_dir, ignore_errors=True)
    log_path = work / "conversion.log"
    with open(log_path, "w") as log:
        CHILD = subprocess.Popen(
            [sys.executable, "-u", str(HERE / "convert_whisperkit.py"), "--hf", str(hf_dir), "--out", str(coreml_dir)],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
        assert CHILD.stdout is not None
        seen = 0
        for line in CHILD.stdout:
            log.write(line)
            if "[conversion]" in line or "Saving Core ML" in line or "Compiled model" in line:
                seen += 1
                emit("conversion", min(0.95, seen / 9), line.strip()[-160:])
        rc = CHILD.wait()
    if rc != 0:
        fail(f"La conversion CoreML a échoué (journal : {log_path}).")
    emit("conversion", 1, "Modèle converti")

    # 8. Installation -----------------------------------------------------
    emit("installation", 0, "Installation du modèle…")
    dest = models_dir / name
    shutil.rmtree(dest, ignore_errors=True)
    dest.mkdir(parents=True)
    for m in ("AudioEncoder", "TextDecoder", "MelSpectrogram", "TextDecoderContextPrefill"):
        src = coreml_dir / "fusion" / f"{m}.mlmodelc"
        if src.exists():
            shutil.copytree(src, dest / f"{m}.mlmodelc")
    # Tokenizer et configuration à côté des modèles : chargement 100 % hors ligne
    for f in ("tokenizer.json", "tokenizer_config.json", "vocab.json", "merges.txt", "normalizer.json",
              "added_tokens.json", "special_tokens_map.json", "preprocessor_config.json",
              "config.json", "generation_config.json"):
        if (hf_dir / f).exists():
            shutil.copy2(hf_dir / f, dest / f)
    result["installe"] = True
    result["duree_min"] = round((time.time() - t_start) / 60, 1)
    (dest / "rapport.json").write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", "utf-8")
    (models_dir / f"{name}.chemin").write_text(str(dest), "utf-8")
    shutil.rmtree(hf_dir, ignore_errors=True)
    shutil.rmtree(coreml_dir, ignore_errors=True)
    emit("termine", 1, f"Modèle « {name} » installé", resultat=result)


if __name__ == "__main__":
    main()
