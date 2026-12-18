#!/usr/bin/env python3
"""Entraînement personnalisé de Whisper sur les échantillons de l'atelier.

Étapes : préparation → modèle de base → évaluation initiale → entraînement
(LoRA) → évaluation finale → fusion → conversion CoreML → installation.

Pendant l'entraînement :
- le modèle reçoit, une fois sur deux, la même amorce qu'en dictée
  (vocabulaire du lexique, phrase précédente), et il est mesuré avec elle ;
- chaque passe est mesurée sur des exemples de validation (hors banc
  d'essai) et la meilleure est gardée (arrêt quand ça ne progresse plus) ;
- l'audio varie à chaque passe (vitesse, volume, bruit, réverbération) ;
- LoRA porte sur l'attention et les couches denses (fc1, fc2) ;
- les exemples de synthèse (comptes rendus lus par une voix du Mac,
  dossier entrainement/synthese/) n'entraînent que le décodeur : le
  vocabulaire, pas la voix.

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
import gc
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
                    "duree": duration, "source": meta.get("source", ""), "banc": bool(meta.get("banc")),
                    "ecrit": (meta.get("texteEcrit") or text).strip(),
                    "rapport": meta.get("rapportId"), "segment": meta.get("segment"), "synthese": False})
    return out


def load_synthetic(data_dir: Path) -> list[dict]:
    """Exemples de synthèse (voix du Mac) : décodeur seulement, jamais mesurés."""
    out = []
    for meta_path in sorted((data_dir / "synthese").glob("*.json")):
        try:
            meta = json.loads(meta_path.read_text("utf-8"))
        except (OSError, ValueError):
            continue
        wav = meta_path.with_suffix(".wav")
        text = (meta.get("texteCible") or "").strip()
        if not wav.exists() or not text:
            continue
        try:
            with wave.open(str(wav), "rb") as w:
                duration = w.getnframes() / float(w.getframerate() or 16000)
        except (OSError, wave.Error, EOFError):
            continue
        if duration > 29.5 or duration < 0.3:
            continue
        out.append({"id": "synthese-" + meta_path.stem, "wav": wav, "text": text, "duree": duration,
                    "source": "synthese", "banc": False, "ecrit": (meta.get("texteEcrit") or text).strip(),
                    "rapport": meta.get("rapportId"), "segment": meta.get("segment"), "synthese": True})
    return out


def previous_texts(samples: list[dict]) -> dict[str, str]:
    """Texte écrit du passage précédent du même compte rendu (lecture guidée)."""
    by_key = {(s["rapport"], s["segment"]): s["ecrit"] for s in samples
              if s.get("rapport") and isinstance(s.get("segment"), int)}
    out = {}
    for s in samples:
        if s.get("rapport") and isinstance(s.get("segment"), int) and s["segment"] > 0:
            prev = by_key.get((s["rapport"], s["segment"] - 1))
            if prev:
                out[s["id"]] = prev
    return out


def validation_split(train: list[dict], minimum: int = 40) -> tuple[list[dict], list[dict]]:
    """Exemples de validation (choix de la meilleure passe), pris dans
    l'entraînement : seulement s'il y en a assez pour s'en priver."""
    if len(train) < max(3, minimum):
        return train, []
    ranked = sorted(train, key=lambda s: hashlib.sha1(("val" + s["id"]).encode()).hexdigest())
    n = min(30, max(5, round(len(train) * 0.12)), len(train) // 3)
    ids = {s["id"] for s in ranked[:n]}
    return [s for s in train if s["id"] not in ids], [s for s in train if s["id"] in ids]


# ───────────────────────── Variations du son ─────────────────────────

def augment(x, rng):
    """Vitesse ±10 %, volume ±6 dB, réverbération et bruit légers.
    Reste sous 30 s (limite de Whisper)."""
    import numpy as np
    n = len(x)
    if n < 1600:
        return x
    lo = max(0.9, n / (30 * 16000 - 160))
    f = float(rng.uniform(lo, 1.1)) if lo < 1.1 else 1.0
    if abs(f - 1) > 0.005:
        m = int(n / f)
        x = np.interp(np.arange(m) * f, np.arange(n), x).astype("float32")
    if rng.random() < 0.3:  # petite pièce
        rt = float(rng.uniform(0.15, 0.45))
        k = int(rt * 16000)
        ir = rng.standard_normal(k).astype("float32") * np.exp(-6.9 * np.arange(k) / k).astype("float32")
        ir[0] = 1.0
        ir /= np.sqrt((ir ** 2).sum())
        size = 1 << int(np.ceil(np.log2(len(x) + k)))
        wet = np.fft.irfft(np.fft.rfft(x, size) * np.fft.rfft(ir, size), size)[:len(x)].astype("float32")
        mix = float(rng.uniform(0.15, 0.35))
        x = (1 - mix) * x + mix * wet
    rms = float(np.sqrt((x ** 2).mean()) + 1e-8)
    if rng.random() < 0.5:  # bruit blanc ou rose, 20 à 40 dB sous la voix
        snr = float(rng.uniform(20, 40))
        noise = rng.standard_normal(len(x)).astype("float32")
        if rng.random() < 0.5:
            spec = np.fft.rfft(noise)
            spec /= np.sqrt(np.arange(1, len(spec) + 1))
            noise = np.fft.irfft(spec, len(x)).astype("float32")
        noise *= rms / (float(np.sqrt((noise ** 2).mean())) + 1e-8) / (10 ** (snr / 20))
        x = x + noise
    x = x * float(10 ** (rng.uniform(-6, 6) / 20))
    return np.clip(x, -1, 1).astype("float32")


def use_cleaned_audio(samples: list[dict], cleaned_dir: Path | None) -> int:
    """Remplace l'audio brut par sa version nettoyée par l'application
    (même son qu'en dictée), quand elle existe. Renvoie leur nombre."""
    if not cleaned_dir:
        return 0
    n = 0
    for s in samples:
        c = cleaned_dir / s["wav"].name
        if c.exists():
            s["wav"] = c
            n += 1
    return n


def split(samples: list[dict], eval_fraction: float) -> tuple[list[dict], list[dict]]:
    """Banc d'essai (exemples réservés dans l'atelier) s'il compte au moins
    5 exemples ; sinon partage déterministe : ~10 % servent à mesurer."""
    bench = [s for s in samples if s["banc"]]
    if len(bench) >= 5:
        return [s for s in samples if not s["banc"]], bench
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


# ───────────────────────── Erreurs graves ─────────────────────────
# Même définition que l'application (CriticalErrors) : côté, chiffres,
# négations et termes du lexique remplacés, omis ou ajoutés à tort.

SIDES = {"droit", "droite", "droits", "droites", "gauche", "gauches", "bilatéral", "bilatérale",
         "bilatéraux", "bilatérales", "homolatéral", "homolatérale", "controlatéral", "controlatérale"}
NEGATIONS = {"pas", "sans", "absence", "aucun", "aucune", "ni", "non", "négatif", "négative",
             "négatifs", "négatives"}
NUMBER_WORDS = {"deux", "trois", "quatre", "cinq", "six", "sept", "huit", "neuf", "dix", "onze", "douze",
                "treize", "quatorze", "quinze", "seize", "vingt", "trente", "quarante", "cinquante",
                "soixante", "cent", "mille"}


def load_lexicon_words(support: Path) -> set[str]:
    try:
        raw = (support / "lexique.json").read_text("utf-8")
        d = json.loads("\n".join(l for l in raw.splitlines() if not l.strip().startswith("//")))
    except (OSError, ValueError):
        return set()
    terms = list(d.get("vocabulaire") or []) + list((d.get("remplacements") or {}).values())
    return {w for t in terms for w in normalize(str(t)).split() if len(w) >= 4}


def category(w: str, lexicon: set[str]) -> str | None:
    if w in SIDES:
        return "cote"
    if w in NEGATIONS:
        return "negation"
    if any(c.isdigit() for c in w) or w in NUMBER_WORDS:
        return "chiffre"
    if w in lexicon:
        return "lexique"
    return None


def align(a: list[str], b: list[str]) -> list[tuple[str | None, str | None]]:
    n, m = len(a), len(b)
    d = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n + 1):
        d[i][0] = i
    for j in range(m + 1):
        d[0][j] = j
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a[i - 1] != b[j - 1]))
    out = []
    i, j = n, m
    while i > 0 or j > 0:
        if i > 0 and j > 0 and d[i][j] == d[i - 1][j - 1] + (a[i - 1] != b[j - 1]):
            out.append((a[i - 1], b[j - 1])); i -= 1; j -= 1
        elif i > 0 and d[i][j] == d[i - 1][j] + 1:
            out.append((a[i - 1], None)); i -= 1
        else:
            out.append((None, b[j - 1])); j -= 1
    return out[::-1]


def critical_errors(refs: list[str], hyps: list[str], lexicon: set[str]) -> dict:
    """{"mots_critiques": n, "erreurs": [{"categorie", "attendu", "obtenu"}…]}"""
    total, errors = 0, []
    for r, h in zip(refs, hyps):
        rw, hw = words(r, True), words(h, True)
        total += sum(1 for w in rw if category(w, lexicon))
        for x, y in align(rw, hw):
            if x == y:
                continue
            c = (category(x, lexicon) if x else None) or (category(y, lexicon) if y else None)
            if c:
                errors.append({"categorie": c, "attendu": x or "", "obtenu": y or ""})
    return {"mots_critiques": total, "erreurs": errors}


# ───────────────────────── Principal ─────────────────────────

def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--support", required=True, help="dossier de données RadWhisper")
    p.add_argument("--base", default="openai/whisper-large-v3-turbo", help="modèle de départ (Hugging Face)")
    p.add_argument("--epochs", type=float, default=0, help="passes sur les données (0 = automatique)")
    p.add_argument("--lr", type=float, default=3e-4)
    p.add_argument("--batch", type=int, default=4)
    p.add_argument("--rank", type=int, default=32, help="rang LoRA")
    p.add_argument("--micro-batch", type=int, default=2,
                   help="exemples traités à la fois (mémoire) ; les gradients sont cumulés jusqu'à --batch")
    p.add_argument("--min-echantillons", type=int, default=30)
    p.add_argument("--eval-fraction", type=float, default=0.1)
    p.add_argument("--nom", default=None, help="nom du modèle installé (défaut : perso-AAAAMMJJ-HHMM)")
    p.add_argument("--installer-toujours", action="store_true",
                   help="installer même si la mesure ne montre pas d'amélioration")
    p.add_argument("--sans-conversion", action="store_true", help="s'arrêter après l'évaluation")
    p.add_argument("--max-steps", type=int, default=0, help="limite d'étapes (tests)")
    p.add_argument("--conversion-seule", action="store_true",
                   help="relancer la conversion du dernier modèle entraîné (après un échec)")
    p.add_argument("--audio-nettoye", default=None,
                   help="dossier de l'audio nettoyé par l'application (<id>.wav), utilisé à la place du brut")
    p.add_argument("--amorce", default=None,
                   help="fichier texte : amorce (vocabulaire) donnée à Whisper en dictée")
    p.add_argument("--validation-min", type=int, default=40,
                   help="exemples d'entraînement à partir desquels une partie sert à choisir la meilleure passe")
    p.add_argument("--sans-augmentation", action="store_true", help="pas de variations du son")
    p.add_argument("--sans-synthese", action="store_true", help="ignorer les exemples de synthèse")
    p.add_argument("--max-synthese", type=float, default=1.0,
                   help="exemples de synthèse au plus, en proportion des exemples réels")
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

    if a.conversion_seule:
        resume_conversion(work, models_dir)
        return

    # 1. Préparation ------------------------------------------------------
    emit("preparation", 0, "Lecture des échantillons…")
    samples = load_samples(data_dir)
    if len(samples) < a.min_echantillons:
        fail(f"{len(samples)} échantillons utilisables : il en faut au moins {a.min_echantillons}. "
             "Continuez la lecture ou la dictée dans l'atelier.")
    n_clean = use_cleaned_audio(samples, Path(a.audio_nettoye) if a.audio_nettoye else None)
    train_set, eval_set = split(samples, a.eval_fraction)
    on_bench = bool(eval_set) and all(s["banc"] for s in eval_set)
    train_set, val_set = validation_split(train_set, a.validation_min)
    total_audio = sum(s["duree"] for s in samples)
    synthetic: list[dict] = [] if a.sans_synthese else load_synthetic(data_dir)
    if synthetic:
        cap = max(0, int(len(train_set) * a.max_synthese))
        ranked = sorted(synthetic, key=lambda s: hashlib.sha1(s["id"].encode()).hexdigest())
        synthetic = ranked[:cap]
    amorce = ""
    if a.amorce:
        try:
            amorce = Path(a.amorce).read_text("utf-8").strip()
        except OSError:
            amorce = ""
    prev_text = previous_texts(samples + synthetic)
    emit("preparation", 1, f"{len(train_set)} échantillons d'entraînement, {len(eval_set)} de contrôle"
         f"{' (banc d’essai)' if on_bench else ''}"
         f"{f', {len(val_set)} de validation' if val_set else ''}"
         f"{f', {len(synthetic)} de synthèse' if synthetic else ''}"
         f" ({total_audio / 60:.0f} min d'audio"
         f"{f', {n_clean} nettoyés comme en dictée' if n_clean else ''})"
         f"{' · amorce de dictée' if amorce else ''}")
    lexicon_words = load_lexicon_words(support)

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
                      # attention partout ; couches denses du décodeur seulement (vocabulaire),
                      # celles de l'encodeur doubleraient la mémoire sur le Mac
                      target_modules=r".*\.(q_proj|k_proj|v_proj|out_proj)$|.*decoder\.layers\.\d+\.(fc1|fc2)$")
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

    aug_rng = np.random.default_rng(1)

    def features(batch, train: bool = False):
        xs = [audio(s) for s in batch]
        if train and not a.sans_augmentation:
            xs = [augment(x, aug_rng) if aug_rng.random() < 0.8 else x for x in xs]
        f = processor.feature_extractor(xs, sampling_rate=16000, return_tensors="pt").input_features
        return f.to(device)

    tok = processor.tokenizer
    sot = model.config.decoder_start_token_id
    sot_prev = tok.convert_tokens_to_ids("<|startofprev|>")
    eot = tok.eos_token_id
    MAX_PROMPT = 223  # comme WhisperKit

    def prompt_tokens(text: str) -> list[int]:
        """[<|startofprev|>] + amorce (comme en dictée : « ␣texte », fin gardée)."""
        if not text:
            return []
        ids = [t for t in tok(" " + text, add_special_tokens=False).input_ids if t < eot]
        return [sot_prev] + ids[-MAX_PROMPT:]

    def train_prompt(s, rng) -> str:
        """Une fois sur deux sans amorce, sinon vocabulaire et/ou phrase précédente."""
        r = rng.random()
        if r < 0.5:
            return ""
        prev = prev_text.get(s["id"], "")
        if not prev and rng.random() < 0.5:
            other = train_set[int(rng.integers(len(train_set)))]
            prev = other["ecrit"] if other["id"] != s["id"] else ""
        prev = " ".join(prev.split())[-200:]
        if r < 0.75:
            return amorce or prev
        return " ".join(x for x in (amorce, prev) if x)

    def decoder_batch(batch, rng):
        """decoder_input_ids et labels ; l'amorce n'est jamais une cible."""
        ins, labs = [], []
        for s in batch:
            target = tok(" " + s["text"]).input_ids  # <|sot|><|fr|><|transcribe|><|notimestamps|> … <|eot|>
            if not target or target[0] != sot:
                target = [sot] + target
            target = target[:441]
            pre = prompt_tokens(train_prompt(s, rng))
            pre = pre[:max(0, 448 - len(target))] if pre else pre
            full = pre + target
            ins.append(full[:-1])
            labs.append([-100] * len(pre) + full[len(pre) + 1:])
        n = max(len(x) for x in ins)
        dec = torch.tensor([x + [eot] * (n - len(x)) for x in ins], device=device)
        lab = torch.tensor([x + [-100] * (n - len(x)) for x in labs], device=device)
        return dec, lab

    eval_prompt = prompt_tokens(amorce)

    def after_sot(ids) -> list[int]:
        ids = [int(t) for t in ids]
        if sot in ids:
            ids = ids[len(ids) - 1 - ids[::-1].index(sot) + 1:]
        return ids

    def free_memory():
        gc.collect()
        if device == "mps":
            torch.mps.empty_cache()

    def is_oom(e: Exception) -> bool:
        return "out of memory" in str(e).lower()

    def generate(chunk, adapter: bool):
        with torch.no_grad():
            kw = dict(input_features=features(chunk), language="fr", task="transcribe",
                      max_new_tokens=min(220, 440 - len(eval_prompt)), num_beams=1, use_cache=True)
            if eval_prompt:
                kw["prompt_ids"] = torch.tensor(eval_prompt, device=device)
            if adapter:
                out = model.generate(**kw)
            else:
                with model.disable_adapter():
                    out = model.generate(**kw)
        return [tok.decode(after_sot(o), skip_special_tokens=True) for o in out]

    def transcribe(subset, stage, p0, p1, adapter: bool, quiet: bool = False):
        """Comme en dictée : même amorce (vocabulaire) que l'application.
        Mémoire saturée : on libère et on reprend exemple par exemple."""
        model.eval()
        free_memory()
        hyps = []
        bs = max(1, min(a.micro_batch, a.batch))
        for i in range(0, len(subset), bs):
            chunk = subset[i:i + bs]
            try:
                hyps += generate(chunk, adapter)
            except RuntimeError as e:
                if not is_oom(e):
                    raise
                free_memory()
                for one in chunk:
                    hyps += generate([one], adapter)
            done = min(len(subset), i + bs)
            if not quiet:
                emit(stage, p0 + (p1 - p0) * done / len(subset), f"Transcription des contrôles {done}/{len(subset)}")
        free_memory()
        model.train()
        return [h.strip() for h in hyps]

    refs = [s["text"] for s in eval_set]

    # 3. Évaluation initiale ----------------------------------------------
    emit("evaluation_initiale", 0, "Mesure du modèle actuel…")
    base_hyps = transcribe(eval_set, "evaluation_initiale", 0, 1, adapter=False)
    base_wer = wer(refs, base_hyps, content_only=True)
    base_wer_raw = wer(refs, base_hyps, content_only=False)
    base_crit = critical_errors(refs, base_hyps, lexicon_words)
    emit("evaluation_initiale", 1, f"Erreurs du modèle actuel : {base_wer * 100:.1f} % des mots, "
         f"{len(base_crit['erreurs'])} grave(s) sur {base_crit['mots_critiques']} mots critiques",
         wer=base_wer)

    # 4. Entraînement -----------------------------------------------------
    # Avec validation, on prévoit plus de passes : l'arrêt anticipé choisit.
    if a.epochs:
        epochs = a.epochs
    elif val_set:
        epochs = 8 if len(train_set) < 100 else 6 if len(train_set) < 300 else 4
    else:
        epochs = 5 if len(train_set) < 100 else 4 if len(train_set) < 300 else 3
    real_batches = math.ceil(len(train_set) / a.batch)
    synth_batches = math.ceil(len(synthetic) / a.batch) if synthetic else 0
    steps_per_epoch = real_batches + synth_batches
    total_steps = max(1, int(steps_per_epoch * epochs))
    if a.max_steps:
        total_steps = min(total_steps, a.max_steps)
    warmup = max(1, int(total_steps * 0.1))
    params = [p for p in model.parameters() if p.requires_grad]
    opt = torch.optim.AdamW(params, lr=a.lr, weight_decay=0.01)
    sched = torch.optim.lr_scheduler.LambdaLR(
        opt, lambda s: (s + 1) / warmup if s < warmup else max(0.0, (total_steps - s) / max(1, total_steps - warmup)))

    emit("entrainement", 0, f"{epochs:g} passes au plus, {total_steps} étapes"
         f"{' · meilleure passe choisie sur la validation' if val_set else ''}")
    rng = np.random.default_rng(0)
    step = 0
    losses: list[float] = []
    t0 = time.time()
    trainable = [(n_, p_) for n_, p_ in model.named_parameters() if p_.requires_grad]
    encoder = model.get_base_model().get_encoder()
    val_refs = [s["text"] for s in val_set]
    best = {"score": None, "epoch": 0, "state": None}
    history: list[dict] = []
    patience = 0
    epoch = 0

    def validate(ep: int) -> bool:
        """Mesure la passe ; garde la meilleure. Faux = arrêter."""
        nonlocal patience
        try:
            hyps = transcribe(val_set, "entrainement", step / total_steps, step / total_steps, adapter=True, quiet=True)
        except RuntimeError as e:
            if not is_oom(e):
                raise
            free_memory()
            emit("entrainement", step / total_steps,
                 f"Passe {ep} : mémoire insuffisante pour la validation, elle est abandonnée "
                 "(l'entraînement continue sans choix de la meilleure passe)")
            val_set.clear()
            best.update(state=None, epoch=0)
            return True
        w = wer(val_refs, hyps, content_only=True)
        g = len(critical_errors(val_refs, hyps, lexicon_words)["erreurs"])
        n_words = sum(len(words(r, True)) for r in val_refs) or 1
        score = w + g / n_words  # une erreur grave compte double
        history.append({"passe": ep, "wer": round(w, 4), "graves": g})
        better = best["score"] is None or score < best["score"] - 1e-9
        if better:
            best.update(score=score, epoch=ep,
                        state={n_: p_.detach().to("cpu", copy=True) for n_, p_ in trainable})
            patience = 0
        else:
            patience += 1
        emit("entrainement", step / total_steps,
             f"Passe {ep} : validation {w * 100:.1f} % d'erreurs, {g} grave(s)"
             f"{' (meilleure)' if better else ''}", validation=history[-1])
        return patience < 2

    model.train()
    while step < total_steps:
        epoch += 1
        order = [("r", list(rng.permutation(len(train_set))[i:i + a.batch]))
                 for i in range(0, len(train_set), a.batch)]
        if synthetic:
            sp = rng.permutation(len(synthetic))
            order += [("s", list(sp[i:i + a.batch])) for i in range(0, len(synthetic), a.batch)]
            order = [order[k] for k in rng.permutation(len(order))]
        for kind, idx in order:
            if step >= total_steps:
                break
            batch = [(train_set if kind == "r" else synthetic)[j] for j in idx]
            mb = max(1, min(a.micro_batch, len(batch)))
            loss_sum = 0.0
            for k in range(0, len(batch), mb):
                part = batch[k:k + mb]
                weight = len(part) / len(batch)
                dec, lab = decoder_batch(part, rng)
                if kind == "r":
                    loss = model(input_features=features(part, train=True),
                                 decoder_input_ids=dec, labels=lab).loss
                else:
                    # Synthèse : l'encodeur (la voix) n'apprend rien, seul le décodeur (la langue)
                    with torch.no_grad():
                        enc = encoder(features(part, train=True)).last_hidden_state
                    loss = 0.5 * model(encoder_outputs=(enc,), decoder_input_ids=dec, labels=lab).loss
                (loss * weight).backward()
                loss_sum += float(loss.detach().cpu()) * weight
                del loss, dec, lab
            loss = torch.tensor(loss_sum)
            torch.nn.utils.clip_grad_norm_(params, 1.0)
            opt.step()
            sched.step()
            opt.zero_grad(set_to_none=True)
            step += 1
            losses.append(float(loss.detach().cpu()))
            if device == "mps" and step % 10 == 0:
                torch.mps.empty_cache()
            elapsed = time.time() - t0
            remaining = elapsed / step * (total_steps - step)
            avg = sum(losses[-20:]) / len(losses[-20:])
            emit("entrainement", step / total_steps,
                 f"Étape {step}/{total_steps} · perte {avg:.3f} · reste ≈ {remaining / 60:.0f} min",
                 perte=avg)
        if val_set and not validate(epoch):
            emit("entrainement", 1, f"Arrêt après la passe {epoch} : la validation ne progresse plus")
            break
    if val_set and best["state"] is not None:
        if history and history[-1]["passe"] != best["epoch"]:
            with torch.no_grad():
                for n_, p_ in trainable:
                    p_.copy_(best["state"][n_].to(p_.device))
        emit("entrainement", 1, f"Passe retenue : {best['epoch']} sur {epoch}")
    best["state"] = None
    model.config.use_cache = True

    # 5. Évaluation finale ------------------------------------------------
    emit("evaluation_finale", 0, "Mesure du modèle personnalisé…")
    new_hyps = transcribe(eval_set, "evaluation_finale", 0, 1, adapter=True)
    new_wer = wer(refs, new_hyps, content_only=True)
    new_wer_raw = wer(refs, new_hyps, content_only=False)
    new_crit = critical_errors(refs, new_hyps, lexicon_words)
    emit("evaluation_finale", 1, f"Erreurs du modèle personnalisé : {new_wer * 100:.1f} % des mots, "
         f"{len(new_crit['erreurs'])} grave(s) sur {new_crit['mots_critiques']} mots critiques",
         wer=new_wer)

    # Meilleur sur l'ensemble des mots, sans plus d'erreurs graves
    fewer_or_equal_grave = len(new_crit["erreurs"]) <= len(base_crit["erreurs"])
    improved = fewer_or_equal_grave and (
        new_wer < base_wer or (new_wer == base_wer and new_wer_raw < base_wer_raw))
    examples = [{"attendu": r, "avant": b, "apres": n}
                for r, b, n in zip(refs, base_hyps, new_hyps) if b != n][:8]
    result = {
        "nom": name, "base": a.base, "date": dt.datetime.now().isoformat(timespec="seconds"),
        "echantillons_entrainement": len(train_set), "echantillons_controle": len(eval_set),
        "minutes_audio": round(total_audio / 60, 1), "passes": epochs, "etapes": total_steps,
        "wer_avant": round(base_wer, 4), "wer_apres": round(new_wer, 4),
        "wer_brut_avant": round(base_wer_raw, 4), "wer_brut_apres": round(new_wer_raw, 4),
        "ameliore": improved, "installe": False, "exemples": examples,
        "banc_essai": on_bench, "audio_nettoye": n_clean,
        "graves_avant": len(base_crit["erreurs"]), "graves_apres": len(new_crit["erreurs"]),
        "mots_critiques": base_crit["mots_critiques"],
        "erreurs_graves": new_crit["erreurs"][:12],
        "validation": history, "passe_retenue": best["epoch"] or None,
        "echantillons_validation": len(val_set), "echantillons_synthese": len(synthetic),
        "amorce": bool(amorce), "augmentation": not a.sans_augmentation,
    }

    if a.sans_conversion or not (improved or a.installer_toujours):
        result["duree_min"] = round((time.time() - t_start) / 60, 1)
        if not improved:
            result["message"] = ("Le modèle personnalisé fait plus d'erreurs graves : il n'a pas été installé."
                                 if not fewer_or_equal_grave and new_wer < base_wer else
                                 "Le modèle personnalisé n'est pas meilleur : il n'a pas été installé.")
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

    # Si la conversion échoue, elle pourra être relancée seule (--conversion-seule)
    (work / "en-attente.json").write_text(
        json.dumps({"nom": name, "resultat": result, "debut": t_start}, ensure_ascii=False), "utf-8")
    convert_and_install(hf_dir, work, models_dir, name, result, t_start)


def convert_and_install(hf_dir: Path, work: Path, models_dir: Path, name: str, result: dict, t_start: float) -> None:
    global CHILD
    # 7. Conversion CoreML ------------------------------------------------
    emit("conversion", 0, "Conversion pour la puce Apple (CoreML)…")
    if os.environ.get("RW_TEST_ECHEC_CONVERSION"):   # test de la reprise (CI)
        fail("Échec simulé de la conversion (RW_TEST_ECHEC_CONVERSION).")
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
    (work / "en-attente.json").unlink(missing_ok=True)
    emit("termine", 1, f"Modèle « {name} » installé", resultat=result)




def resume_conversion(work: Path, models_dir: Path) -> None:
    """Relance la conversion d'un modèle déjà entraîné et fusionné."""
    hf_dir = work / "fusion"
    if not list(hf_dir.glob("*.safetensors")) or not (hf_dir / "tokenizer.json").exists():
        fail("Les poids du modèle entraîné sont introuvables : relancez l'entraînement.")
    try:
        pending = json.loads((work / "en-attente.json").read_text("utf-8"))
    except (OSError, ValueError):
        # Entraînement fait par une version précédente : mesures non conservées
        name = "perso-" + dt.datetime.fromtimestamp((hf_dir / "tokenizer.json").stat().st_mtime).strftime("%Y%m%d-%H%M")
        pending = {"nom": name, "resultat": {
            "nom": name, "date": dt.datetime.now().isoformat(timespec="seconds"),
            "wer_avant": 0, "wer_apres": 0, "ameliore": True, "installe": False,
            "message": "Conversion relancée : mesurez ce modèle sur le banc d'essai (onglet Données)."}}
    for step in ("preparation", "modele", "evaluation_initiale", "entrainement", "evaluation_finale", "fusion"):
        emit(step, 1)
    convert_and_install(hf_dir, work, models_dir, pending["nom"], pending["resultat"], time.time())


if __name__ == "__main__":
    main()
