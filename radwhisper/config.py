"""Chargement de la configuration (config.toml, lexique.json, macros/).

Les fichiers par défaut sont livrés dans ``radwhisper/defaults`` et copiés dans
le dossier utilisateur au premier lancement. Les valeurs absentes du fichier
utilisateur sont complétées par les valeurs par défaut (fusion récursive), ce
qui permet d'ajouter des options dans de futures versions sans casser les
configurations existantes.
"""

from __future__ import annotations

import copy
import json
import os
import shutil
import tomllib
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

DEFAULTS_DIR = Path(__file__).parent / "defaults"


def user_config_dir() -> Path:
    env = os.environ.get("RADWHISPER_CONFIG_DIR")
    if env:
        return Path(env).expanduser()
    return Path.home() / "Library" / "Application Support" / "RadWhisper"


def user_log_dir() -> Path:
    return Path.home() / "Library" / "Logs" / "RadWhisper"


def _deep_merge(base: dict, override: dict) -> dict:
    out = copy.deepcopy(base)
    for k, v in override.items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = _deep_merge(out[k], v)
        else:
            out[k] = v
    return out


def ensure_user_files(target: Path | None = None) -> Path:
    """Copie les fichiers par défaut s'ils n'existent pas encore."""
    target = target or user_config_dir()
    target.mkdir(parents=True, exist_ok=True)
    for name in ("config.toml", "lexique.json"):
        if not (target / name).exists():
            shutil.copy2(DEFAULTS_DIR / name, target / name)
    macros = target / "macros"
    if not macros.exists():
        shutil.copytree(DEFAULTS_DIR / "macros", macros)
    return target


@dataclass
class Config:
    data: dict[str, Any]
    lexicon: dict[str, Any]
    directory: Path
    profiles: dict[str, dict[str, Any]] = field(default_factory=dict)

    # Accès pratique : cfg["stt"]["modele"]
    def __getitem__(self, key: str) -> dict[str, Any]:
        return self.data[key]

    @property
    def macros_dir(self) -> Path:
        return self.directory / "macros"

    def processing_settings(self, bundle_id: str | None) -> dict[str, Any]:
        """Réglages de post-traitement effectifs pour l'application donnée.

        Fusionne [postprocess] et [llm] (préfixées ``llm_``) puis applique le
        profil de l'application au premier plan s'il existe.
        """
        s: dict[str, Any] = dict(self.data["postprocess"])
        for k, v in self.data["llm"].items():
            s[f"llm_{k}"] = v
        s["style_llm"] = "neutre"
        prof = self.profiles.get(bundle_id or "", {})
        for k, v in prof.items():
            if k in self.data["llm"]:
                s[f"llm_{k}"] = v
            else:
                s[k] = v
        return s


def load_config(directory: Path | None = None, create: bool = True) -> Config:
    directory = directory or user_config_dir()
    if create:
        ensure_user_files(directory)

    with open(DEFAULTS_DIR / "config.toml", "rb") as f:
        defaults = tomllib.load(f)
    user: dict[str, Any] = {}
    cfg_path = directory / "config.toml"
    if cfg_path.exists():
        with open(cfg_path, "rb") as f:
            user = tomllib.load(f)

    # Les profils par défaut ne sont pas fusionnés : si l'utilisateur
    # définit [profils], ses profils remplacent ceux livrés.
    default_profiles = defaults.pop("profils", {})
    user_profiles = user.pop("profils", None)
    data = _deep_merge(defaults, user)
    profiles = user_profiles if user_profiles is not None else default_profiles

    lex_path = directory / "lexique.json"
    if not lex_path.exists():
        lex_path = DEFAULTS_DIR / "lexique.json"
    with open(lex_path, encoding="utf-8") as f:
        lexicon = json.load(f)

    return Config(data=data, lexicon=lexicon, directory=directory, profiles=profiles)
