"""Niveau 1 — commandes vocales françaises et nettoyage de la transcription brute.

Principe : chaque commande reconnue (« virgule », « à la ligne »…) est
remplacée par un *jeton* (caractère de la zone Unicode privée) qui ne peut pas
être confondu avec du texte, ni modifié par le lexique. La ponctuation que
Whisper a éventuellement ajoutée autour de la commande est absorbée : la
commande explicite de l'utilisateur fait foi. Les jetons sont ensuite rendus
en caractères (``render_tokens``) puis la typographie est normalisée.
"""

from __future__ import annotations

import re

# ── Jetons ────────────────────────────────────────────────────────────────
_T = {
    "PARA": "",
    "NL": "",
    "COMMA": "",
    "SEMI": "",
    "COLON": "",
    "PERIOD": "",
    "QUESTION": "",
    "EXCLAM": "",
    "ELLIPSIS": "",
    "LPAREN": "",
    "RPAREN": "",
    "LQUOTE": "",
    "RQUOTE": "",
    "DASH": "",
    "SLASH": "",
}
_RENDER = {
    "PARA": "\n\n",
    "NL": "\n",
    "COMMA": ",",
    "SEMI": ";",
    "COLON": ":",
    "PERIOD": ".",
    "QUESTION": "?",
    "EXCLAM": "!",
    "ELLIPSIS": "…",
    "LPAREN": "(",
    "RPAREN": ")",
    "LQUOTE": "«",
    "RQUOTE": "»",
    "SLASH": "/",
}
TOKEN_CHARS = "".join(_T.values())
PUNCT_TOKENS = {"COMMA", "SEMI", "COLON", "PERIOD", "QUESTION", "EXCLAM", "ELLIPSIS"}

# ── Commandes (expressions régulières, sans tenir compte de la casse) ──────
# Séparateurs souples : Whisper écrit indifféremment « point-virgule »,
# « point virgule », « Point, virgule »…
_S = r"[\s\-,]+"          # séparateur entre mots
_A = r"[’']\s*"            # apostrophe
_OUVR = r"ouvr(?:ez|ir|e|ons)"
_FERM = r"ferm(?:ez|er|e|ons)"

COMMANDS: list[tuple[str, str]] = [
    ("PARA", rf"nouveau{_S}paragraphe|nouvel{_S}alin[ée]a|saut{_S}de{_S}paragraphe"),
    ("NL", rf"(?:retour{_S})?[àa]{_S}la{_S}ligne|nouvelle{_S}ligne|retour{_S}ligne"),
    ("SEMI", rf"point{_S}virgule"),
    ("QUESTION", rf"point{_S}d{_A}interrogation"),
    ("EXCLAM", rf"point{_S}d{_A}exclamation"),
    ("ELLIPSIS", rf"points{_S}de{_S}suspension|trois{_S}petits{_S}points"),
    ("COLON", rf"deux{_S}points"),
    ("PERIOD", rf"point{_S}final"),
    ("LPAREN", rf"{_OUVR}{_S}(?:la{_S})?parenth[èe]se|parenth[èe]se{_S}ouvrante"),
    ("RPAREN", rf"{_FERM}{_S}(?:la{_S})?parenth[èe]se|parenth[èe]se{_S}fermante"),
    ("LQUOTE", rf"{_OUVR}{_S}(?:les{_S})?guillemets?"),
    ("RQUOTE", rf"{_FERM}{_S}(?:les{_S})?guillemets?"),
    ("SLASH", rf"barre{_S}oblique"),
    ("DASH", r"tiret"),
    ("COMMA", r"virgule"),
    ("PERIOD_ALONE", r"point"),  # « point » seul : contrôlé par _point_is_command
]

# Ponctuation que Whisper a pu coller autour d'une commande (absorbée)
_ABSORB = r"[\s,;:.!?…]*"

_CMD_RE = re.compile(
    _ABSORB
    + r"(?<![\w’'-])(?:"
    + "|".join(f"(?P<{name}_{i}>{pat})" for i, (name, pat) in enumerate(COMMANDS))
    + r")(?![\w’'-])"
    + _ABSORB,
    re.IGNORECASE,
)

# « point » est un nom commun dans ces contextes : ce n'est pas une commande
_POINT_NOUN_BEFORE = {
    "le", "un", "ce", "au", "du", "en", "chaque", "quel", "tel", "même", "premier",
    "second", "deuxième", "troisième", "dernier", "dernière", "bon", "mauvais", "ton",
    "son", "mon", "notre", "votre", "leur", "cet", "point",
}
_POINT_NOUN_AFTER = re.compile(
    r"\s*(?:de\b|d[’']|du\b|des\b|sur\b|culminant|commun|fort|faible|noir|chaud|"
    r"cl[ée]\b|mort\b|critique|focal|douloureux|précis|important|essentiel|central)",
    re.IGNORECASE,
)


def _point_is_command(m: re.Match) -> bool:
    start = m.start(m.lastgroup)
    end = m.end(m.lastgroup)
    before = m.string[:start]
    prev_words = re.findall(r"[\w’']+", before[-40:])
    if prev_words and prev_words[-1].lower() in _POINT_NOUN_BEFORE:
        return False
    if _POINT_NOUN_AFTER.match(m.string, end):
        return False
    return True


def has_punctuation_command(text: str, point_alone: bool = True) -> bool:
    for m in _CMD_RE.finditer(text):
        name = m.lastgroup.rsplit("_", 1)[0]
        if name == "PERIOD_ALONE":
            if point_alone and _point_is_command(m):
                return True
        elif name in PUNCT_TOKENS:
            return True
    return False


def apply_commands(text: str, point_alone: bool = True) -> str:
    """Remplace les commandes vocales par des jetons."""

    def repl(m: re.Match) -> str:
        name = m.lastgroup.rsplit("_", 1)[0]
        if name == "PERIOD_ALONE":
            if not (point_alone and _point_is_command(m)):
                return m.group(0)
            name = "PERIOD"
        return " " + _T[name] + " "

    return _CMD_RE.sub(repl, text)


def render_tokens(text: str) -> str:
    """Remplace les jetons par la ponctuation finale."""
    for name, ch in _RENDER.items():
        text = text.replace(_T[name], ch)
    # Tiret : puce en début de ligne, tiret d'incise sinon
    dash = _T["DASH"]
    out = []
    for line in text.split("\n"):
        stripped = line.lstrip()
        if stripped.startswith(dash):
            line = "- " + stripped[1:].lstrip()
        out.append(line.replace(dash, " – "))
    return "\n".join(out)


# ── Nettoyage de la sortie Whisper ────────────────────────────────────────
_HESITATIONS = re.compile(
    r"(?<![\w’'-])(?:euh+|heu+|hum+|hm+|mmh+|bah|ben\s+euh)(?![\w’'-])[\s,]*",
    re.IGNORECASE,
)


def remove_hesitations(text: str) -> str:
    return _HESITATIONS.sub(" ", text)


def _is_plain_capitalized(word: str) -> bool:
    """« La » → True ; « IRM », « T2 », « Doppler »(protégé ailleurs) → selon la casse."""
    return len(word) >= 1 and word[0].isupper() and (len(word) == 1 or word[1:].islower())


def strip_whisper_punctuation(text: str, protected: set[str] | frozenset = frozenset()) -> str:
    """Supprime la ponctuation ajoutée par Whisper (hors décimales « 2,5 » / « 3.5 »).

    Les majuscules qui suivaient une fin de phrase supprimée sont remises en
    minuscule, sauf mots protégés (noms propres, termes du vocabulaire).
    """

    def lower_after_stop(m: re.Match) -> str:
        word = m.group(3)
        if word in protected or not _is_plain_capitalized(word):
            return m.group(0)
        return m.group(1) + m.group(2) + word.lower()

    text = re.sub(r"([.!?…]+)(\s+)([^\W\d_][\w’'-]*)", lower_after_stop, text)
    # Ponctuation hors décimales
    text = re.sub(r"(?<!\d)[,.]|[,.](?!\d)|[;:!?…]", " ", text)
    return text
