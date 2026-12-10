"""Czyste dopasowanie nazw drużyn do kafli bukmacherów.

Ten moduł nie dotyka przeglądarki ani API — dzięki temu reguły dopasowania
można uruchomić w testach jednostkowych. `lv-place.py` wstrzykuje go do
programu harnessu przez `LV_SKILL_DIR`.
"""

from __future__ import annotations

import re
import unicodedata

# ø, æ, ß, đ, œ, ı NIE rozkładają się w NFD na literę + znak diakrytyczny —
# zostawały w tokenie i psuły wyszukiwarkę („Bodø/Glimt” dawało „bod”).
NORDIC_TRANSLATE = str.maketrans(
    {
        "ø": "o",
        "Ø": "O",
        "æ": "ae",
        "Æ": "AE",
        "å": "a",
        "Å": "A",
        "ð": "d",
        "Ð": "D",
        "þ": "th",
        "Þ": "Th",
        "ß": "ss",
        "đ": "d",
        "Đ": "D",
        "œ": "oe",
        "Œ": "OE",
        "ı": "i",
    }
)


def norm(s: object) -> str:
    """Lowercase, bez diakrytyków, z rozłożeniem nordyckich ligatur."""
    text = str(s or "").translate(NORDIC_TRANSLATE)
    text = unicodedata.normalize("NFD", text)
    text = "".join(ch for ch in text if unicodedata.category(ch) != "Mn")
    return text.lower().replace("ł", "l").strip()


# Prefiksy i sufiksy klubowe, które nie pomagają w wyszukiwaniu. `acf` brakowało
# do 2026-11-08: „ACF Fiorentina” dawało zapytanie „acf”, a STS nie ma takiego
# kafla — stąd `event_not_found` i wyczerpane próby AKO.
GENERIC = {
    "fc",
    "cf",
    "sc",
    "ac",
    "afc",
    "acf",
    "cfc",
    "cff",
    "bk",
    "ks",
    "mks",
    "gks",
    "rks",
    "club",
    "clube",
    "sport",
    "sporting",
    "athletic",
    "atletico",
    "united",
    "city",
    "town",
    "real",
    "de",
    "la",
    "el",
    "the",
    "kobiety",
    "women",
    "balompie",
    "tc",
    "sk",
    "fk",
    "ii",
    "b",
    "u19",
    "u21",
    "u23",
    "ii.",
    "calcio",
    "futbol",
    "fussball",
    "football",
    "sv",
    "vfb",
    "vfl",
    "tsg",
    "ssc",
    "as",
    "us",
    "ss",
    "rc",
    "rcd",
    "cd",
    "ud",
    "sd",
    "ca",
    "if",
    "ik",
    "nk",
    "hnk",
    "gnk",
    "krc",
    "kaa",
    "rsc",
    "fsv",
    "bsc",
    "osc",
    "ogc",
    "stade",
    "olympique",
    "racing",
    "deportivo",
    "utd",
}

# Nazwy w bazie są oryginalne (FC Bayern München, FC Internazionale Milano), STS
# pisze po polsku (Bayern Monachium, Inter Mediolan), Superbet po niemiecku lub
# angielsku. Aliasy dotyczą miasta/klubu, nie prefiksu („ACF” usuwa GENERIC).
ALIAS_GROUPS = [
    {"bodo", "bodoe"},
    {"madrid", "madryt"},
    {"munchen", "munich", "monachium"},
    {"milano", "milan", "mediolan"},
    {"internazionale", "inter"},
    {"torino", "turin", "turyn"},
    {"roma", "rome", "rzym"},
    {"napoli", "naples", "neapol"},
    {"koln", "cologne", "kolonia"},
    {"bremen", "brema"},
    {"nurnberg", "nuremberg", "norymberga"},
    {"hannover", "hanower"},
    {"lisboa", "lisbon", "lizbona"},
    {"praha", "prague", "praga"},
    {"wien", "vienna", "wieden"},
    {"london", "londyn"},
    {"kobenhavn", "copenhagen", "kopenhaga"},
    {"moskva", "moscow", "moskwa"},
    {"beograd", "belgrade", "belgrad"},
    {"bucuresti", "bucharest", "bukareszt"},
    {"brugge", "bruges", "brugia"},
    {"venezia", "venice", "wenecja"},
    {"firenze", "florence", "florencja"},
    {"genova", "genoa", "genua"},
    {"sevilla", "seville", "sewilla"},
    {"mallorca", "majorka"},
    {"athens", "ateny"},
    {"kyiv", "kiev", "kijow"},
    {"warszawa", "warsaw"},
    {"krakow", "cracow"},
    {"marseille", "marsylia"},
    {"paris", "paryz"},
    {"zurich", "zurych"},
    {"geneve", "geneva", "genewa"},
    {"basel", "bazylea"},
    {"antwerpen", "antwerp", "antwerpia"},
    {"dinamo", "dynamo"},
    {"monchengladbach", "gladbach"},
    {"nottingham", "nottm"},
    # STS pisze „Rennes”, baza „Stade Rennais FC 1901”.
    {"rennais", "rennes"},
    # Polskie egzonimy używane przez STS (zweryfikowane na ofercie 2026-12-07..08).
    {"leipzig", "lipsk"},
    {"bologna", "bolonia"},
    {"plzen", "pilzno"},
    {"olympiacos", "olympiakos"},
    {"shakhtar", "szachtar"},
    {"donetsk", "donieck"},
    {"bratislava", "bratyslawa"},
    {"lyonnais", "lyon"},
    {"zagreb", "zagrzeb"},
    {"budapest", "budapeszt"},
    {"nice", "nicea"},
    {"wolverhampton", "wolves"},
    {"brussels", "bruxelles", "bruksela"},
    {"thessaloniki", "saloniki"},
    {"piraeus", "pireus"},
    {"united", "utd"},
    {"atletico", "atl"},
]
ALIASES = {token: group for group in ALIAS_GROUPS for token in group}

# Aliasy na poziomie pełnej nazwy klubu — pojedynczy token z ALIAS_GROUPS byłby
# zbyt szeroki (np. „paris” ↔ „psg” pomyliłoby Paris FC z Paris Saint-Germain).
PHRASE_ALIAS_GROUPS = [
    {"paris saint germain", "paris sg", "psg"},
]


def words_of(text: object) -> set[str]:
    return set(re.split(r"[^a-z0-9]+", norm(text)))


def key_tokens(team: object) -> list[str]:
    """Tokeny identyfikujące klub: bez prefiksów typu FC/ACF/CFC i bez cyfr."""
    raw = [token for token in re.split(r"[^a-z0-9]+", norm(team)) if token]
    tokens = [token for token in raw if len(token) >= 3 and token not in GENERIC and not token.isdigit()]
    if not tokens:
        tokens = [token for token in raw if len(token) >= 2 and not token.isdigit()]
    return tokens


def variants(token: str) -> set[str]:
    return ALIASES.get(token, {token})


def _phrase_pattern(phrase: str) -> str:
    parts = [re.escape(part) for part in phrase.split() if part]
    return r"(?<![a-z0-9])" + r"[^a-z0-9]+".join(parts) + r"(?![a-z0-9])"


def phrase_aliases(team: object) -> set[str]:
    """Dodatkowe warianty całej nazwy klubu (np. Paris Saint-Germain ↔ PSG)."""
    haystack = norm(team)
    matched: set[str] = set()
    for group in PHRASE_ALIAS_GROUPS:
        if any(re.search(_phrase_pattern(phrase), haystack) for phrase in group):
            matched.update(group)
    return matched


def team_position(text: object, team: object) -> int:
    """Indeks pierwszego charakterystycznego słowa drużyny; -1 = brak."""
    tokens = key_tokens(team)
    aliases = phrase_aliases(team)
    if not tokens and not aliases:
        return -1
    haystack = norm(text)
    best = -1
    candidates = set(variants(tokens[0])) if tokens else set()
    candidates.update(aliases)
    for variant in candidates:
        match = re.search(_phrase_pattern(variant), haystack)
        if match and (best < 0 or match.start() < best):
            best = match.start()
    return best


def text_has_team(text: object, team: object) -> bool:
    return team_position(text, team) >= 0


# Drużyny młodzieżowe, rezerwy, kobiety: kafel z takim znacznikiem pasuje po
# nazwach do meczu seniorów („warszawa” + „krakow” → Escola Varsovia U19).
SQUAD_MARKERS = {
    "u16",
    "u17",
    "u18",
    "u19",
    "u20",
    "u21",
    "u22",
    "u23",
    "ii",
    "iii",
    "kobiety",
    "women",
    "ladies",
    "rezerwy",
}


def squad_markers(text: object) -> set[str]:
    tokens = set(re.split(r"[^a-z0-9]+", norm(text)))
    found = tokens & SQUAD_MARKERS
    if "[k]" in norm(text) or "(k)" in norm(text):
        found.add("kobiety")
    return found


# Wyróżniki klubów z tego samego miasta — nie wchodzą do `search_queries` (bo są
# w `GENERIC`), ale muszą rozróżniać kluby na kaflach: Manchester United ≠ City,
# Real Madryt ≠ Atletico Madryt, AC Milan ≠ Inter Mediolan.
CLUB_QUALIFIER_CANON = {
    "united": "united",
    "utd": "united",
    "city": "city",
    "wednesday": "wednesday",
    "rovers": "rovers",
    "real": "real",
    "atletico": "atletico",
    "atl": "atletico",
    "inter": "inter",
    "internazionale": "inter",
    "sparta": "sparta",
    "slavia": "slavia",
}
CONFLICTING_QUALIFIERS = (
    ("united", "city"),
    ("united", "wednesday"),
    ("city", "rovers"),
    ("real", "atletico"),
    ("sparta", "slavia"),
)


def qualifier_positions(text: object) -> dict[str, int]:
    """Najwcześniejsza pozycja każdego kanonicznego wyróżnika klubu w tekście."""
    haystack = norm(text)
    positions: dict[str, int] = {}
    for match in re.finditer(r"[a-z0-9]+", haystack):
        canon = CLUB_QUALIFIER_CANON.get(match.group(0))
        if canon and canon not in positions:
            positions[canon] = match.start()
    return positions


def team_coverage(text: object, home: object, away: object) -> int:
    """Ile słów kluczowych OBU drużyn jest w tekście; 0 = brak dopasowania.

    Świadomie wymaga kolejności gospodarz → gość: kafel „Juventus – Fiorentina”
    nie może zostać uznany za zlecenie „Fiorentina – Juventus” bez sprawdzenia,
    czy to na pewno ten sam mecz. Wyjątki (mecze rezerw/kobiet) odrzuca
    `squad_markers`, a rywali z tego samego miasta (United/City, Real/Atletico,
    Milan/Inter) rozróżnia `CLUB_QUALIFIER_CANON`.
    """
    home_pos = team_position(text, home)
    away_pos = team_position(text, away)
    if home_pos < 0 or away_pos < 0:
        return 0
    same_primary = key_tokens(home)[:1] == key_tokens(away)[:1]
    if home_pos > away_pos and not same_primary:
        return 0
    if squad_markers(text) - squad_markers(f"{home} {away}"):
        return 0
    home_q = qualifier_positions(home)
    away_q = qualifier_positions(away)
    text_q = qualifier_positions(text)
    both_q = set(home_q) | set(away_q)
    # Inter Mediolan vs AC Milan: „inter” na kaflu przy braku „inter” w zleceniu = inny klub.
    if "inter" in text_q and "inter" not in both_q:
        return 0
    # Para przeciwstawnych wyróżników (United vs City, Real vs Atletico…):
    # bukmacher może pominąć wyróżnik dla jedynego klubu z miasta („Newcastle”),
    # ale obcy wyróżnik z pary bez naszego to inny klub.
    for first, second in CONFLICTING_QUALIFIERS:
        if first in both_q and second not in both_q and second in text_q and first not in text_q:
            return 0
        if second in both_q and first not in both_q and first in text_q and second not in text_q:
            return 0
    # Derby z tym samym pierwszym tokenem (Manchester United – Manchester City):
    # o kolejności gospodarz → gość rozstrzygają wyróżniki.
    if same_primary:
        only_home = set(home_q) - set(away_q)
        only_away = set(away_q) - set(home_q)
        if only_home and only_away:
            if not (only_home & set(text_q)) or not (only_away & set(text_q)):
                return 0
            home_q_pos = min(text_q[q] for q in only_home if q in text_q)
            away_q_pos = min(text_q[q] for q in only_away if q in text_q)
            if home_q_pos >= away_q_pos:
                return 0
    words = words_of(text)
    haystack = norm(text)
    score = sum(1 for token in key_tokens(home) + key_tokens(away) if variants(token) & words)
    for team in (home, away):
        aliases = phrase_aliases(team)
        if aliases and not any(variants(token) & words for token in key_tokens(team)):
            if any(re.search(_phrase_pattern(alias), haystack) for alias in aliases):
                score += 1
    score += len(both_q & set(text_q))
    return score


def search_queries(home: object, away: object) -> list[str]:
    """Zapytania do wyszukiwarki: pierwsze tokeny z aliasami, potem najdłuższe.

    Wyszukiwarki buków nie lubią pełnych nazw („RCD Espanyol” daje pustkę,
    „espanyol” działa), dlatego nie wysyłamy całej nazwy.
    """
    queries: list[str] = []
    for team in (home, away):
        tokens = key_tokens(team)
        if tokens:
            for value in [tokens[0]] + sorted(variants(tokens[0]) - {tokens[0]}):
                if value not in queries:
                    queries.append(value)
        for alias in sorted(a for a in phrase_aliases(team) if " " not in a):
            if alias not in queries:
                queries.append(alias)
    for team in (home, away):
        tokens = sorted(key_tokens(team), key=len, reverse=True)
        if tokens and tokens[0] not in queries:
            queries.append(tokens[0])
    return queries[:4] or [str(home)]


def pick_best_tile(
    tiles: list[dict],
    home: object,
    away: object,
    href_ok=None,
) -> tuple[str, int]:
    """Najlepszy kafel (href, score) wg pokrycia nazw OBU drużyn."""
    best_href = ""
    best_score = 0
    for tile in tiles or []:
        href = str(tile.get("href") or "")
        text = norm(str(tile.get("text") or "") + " " + href.replace("-", " "))
        if href_ok is not None and not href_ok(href, text):
            continue
        score = team_coverage(text, home, away)
        if score > best_score:
            best_href, best_score = href, score
    return best_href, best_score


def classify_search_failure(trace: list[dict]) -> tuple[str, str]:
    """Brak kafli = awaria wyszukiwarki (retry); kafle bez dopasowania = brak oferty.

    To rozróżnienie jest ważne: `event_not_found` retryuje cały kupon trzy razy,
    a `bookmaker_not_offering` zamyka zlecenie od razu jako świadome pominięcie.
    """
    has_tiles = any(int(item.get("tiles") or 0) > 0 for item in trace or [])
    if has_tiles:
        return "skipped", "bookmaker_not_offering"
    return "failed", "event_not_found"


def search_trace_summary(trace: list[dict]) -> str:
    """Krótki, logowalny ślad wyszukiwania: zapytanie → kafle/dopasowanie."""
    parts = []
    for item in trace or []:
        query = str(item.get("query") or "?")
        tiles = int(item.get("tiles") or 0)
        score = int(item.get("score") or 0)
        parts.append(f"{query}: {tiles} kafli, dopasowanie {score}")
    return "; ".join(parts) or "brak zapytań"
