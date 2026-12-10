#!/usr/bin/env python3
"""
lv-place.py — deterministyczne stawianie kuponu u bukmachera (STS, Superbet) BEZ modelu.

    lv-place.py prepare < zlecenie.json     # nawigacja → rynek → stawka → weryfikacja (nic nie klika „Postaw”)
    lv-place.py commit  < zlecenie.json     # ta sama karta: ponowna weryfikacja → „Postaw” → kupon, saldo
    lv-place.py prepare --dry-run < …       # jak prepare (alias; sprawdzian na sucho)

Zlecenie = wiersz z `lv-api.sh orders` (betId, bookmaker, homeTeam, awayTeam, market,
outcome, odds, stake, …). Wynik: jedna linia `LV_PLACE_RESULT {…}` na stdout:

    state: ready | placed | skipped | failed | not_logged_in | needs_model
    reason/detail        kod i szczegół (jak w lv-api.sh skipped/failed)
    actualOdds, actualStake, ticketId, balanceBefore, balanceAfter, slip, screenshot

DLACZEGO DWIE FAZY: `prepare` trwa najdłużej (strona meczu STS jest ciężka) i NIE
wymaga claimu — zlecenie zostaje w kolejce, więc gdy skrypt odda `needs_model`
(nieznany układ strony, brak rynku), model Hermesa widzi je normalnie i robi
samonaprawę wg playbooka. Dopiero po `ready` cykl robi claim i woła `commit` na
tej samej karcie: krótka ponowna weryfikacja kuponu i jedno kliknięcie.

DLACZEGO BEZ MODELU: 17.09 model potrzebował 6–7 minut na kupon (kilkadziesiąt
wywołań), ten skrypt robi to samo w kilkadziesiąt sekund. Model zostaje do
samonaprawy, gdy strona się zmieni — skrypt wtedy oddaje `needs_model` z krokiem,
na którym padł, i NIGDY nie klika „Postaw” po drodze.

Zasady bezpieczeństwa (te same co w SKILL.md / verification-rules):
- linia rynku DOKŁADNIE ze zlecenia (2 ≠ 2,5), nigdy „najbliższa”;
- kurs na ekranie: wyższy → OK; niższy → OK tylko, gdy ≥ `oddsFloor` zlecenia (próg
  opłacalności po podatku) i spadek ≤ 8 %; zlecenie bez progu → tolerancja 2 %;
  inaczej `skipped odds_drift`;
- stawka DOKŁADNIE ze zlecenia, potwierdzona na przycisku/kuponie;
- kupon musi być pusty przed dodaniem selekcji i mieć 1 selekcję przed „Postaw”;
- po kliknięciu: jedno kliknięcie, potem czytanie (potwierdzenie, błędy, saldo).
Program harnessu (browser-use) dostaje zlecenie przez ŚRODOWISKO (LV_PLACE_ORDER).
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
from os import environ as OS_ENV
from pathlib import Path

HERMES_HOME = Path(OS_ENV.get("HERMES_HOME") or (Path.home() / ".hermes"))
DEFAULT_CDP = "http://localhost:9222"
EXEC_TIMEOUT_S = 150
# Kupon AKO: każda noga to wyszukiwarka + strona meczu + klik — 27.10 test 3 nóg na zimnej
# przeglądarce trwał ~3 min, więc zapas 60 s na nogę (15 nóg ≈ 17 min, cykl nie ma limitu).
AKO_LEG_TIMEOUT_S = 60
BOOKMAKERS = ("sts", "superbet")
# Zmienne o sekretnym kształcie nie wchodzą do harnessu — kod programu bywa logowany.
SECRET_SHAPED = re.compile(r"(TOKEN|SECRET|PASSWORD|PASS|API_KEY|APIKEY|PRIVATE)", re.I)


def emit(result: dict, code: int) -> int:
    print("LV_PLACE_RESULT " + json.dumps(result, ensure_ascii=False))
    return code


def find_browser_use() -> list[str] | None:
    """Ta sama kolejność co Hermes (_find_cli): kopia zarządzana, PATH, ~/.local/bin, uvx."""
    candidates = [HERMES_HOME / "bin", None, Path.home() / ".local" / "bin"]
    if os.name == "nt":
        appdata = OS_ENV.get("APPDATA")
        candidates = [HERMES_HOME / "bin", None, Path(appdata) / "uv" / "bin" if appdata else None]
    for name, argv in (("browser-use", lambda b: [b]), ("uvx", lambda b: [b, "browser-use"])):
        for probe in candidates:
            if probe is None:
                found = shutil.which(name)
            elif probe.is_dir():
                found = shutil.which(name, path=str(probe))
            else:
                found = None
            if found:
                return argv(found)
    return None


# --- Program wykonywany w harnessie browser-use (helpers: goto_url, js, fill_input, …) ---
HARNESS_PROGRAM = r'''
import json, os, re, sys, time, unicodedata

_skill_dir = os.environ.get("LV_SKILL_DIR")
if _skill_dir:
    sys.path.insert(0, _skill_dir)

ORDER = json.loads(os.environ.get("LV_PLACE_ORDER", "{}"))
PHASE = os.environ.get("LV_PLACE_PHASE", "prepare")
SHOT = os.environ.get("LV_PLACE_SHOT", "")
SLUG = str(ORDER.get("bookmaker", ""))
STEP = "start"
SEARCH_TRACE = []

def out(state, reason=None, detail=None, **extra):
    res = {"betId": ORDER.get("betId"), "bookmaker": SLUG, "state": state, "reason": reason,
           "detail": detail, "step": STEP}
    res.update(extra)
    if state in ("needs_model", "failed", "skipped") and SHOT:
        try:
            capture_screenshot(SHOT)
            res["screenshot"] = SHOT
        except Exception:
            pass
    print("LV_PLACE_RESULT " + json.dumps(res, ensure_ascii=False))
    return res

def step(name):
    global STEP
    STEP = name

def js_val(expr):
    try:
        return js(expr)
    except Exception:
        return None

def js_bool(expr):
    return bool(js_val(expr))

def js_str(expr):
    v = js_val(expr)
    return v if isinstance(v, str) else ""

def wait_until(expr, timeout=15.0, poll=0.4):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if js_bool(expr):
            return True
        time.sleep(poll)
    return False

def body_text():
    return js_str("(document.body && document.body.innerText) ? document.body.innerText.slice(0, 40000) : ''")

# Czyste dopasowanie nazw żyje w lv_match.py — testy jednostkowe nie potrzebują
# przeglądarki. LV_SKILL_DIR ustawia run_harness (katalog scripts/).
from lv_match import (
    classify_search_failure,
    norm,
    pick_best_tile,
    search_queries,
    search_trace_summary,
    team_coverage,
    text_has_team,
)

def decode_line(digits):
    """ou25 → ("2.5", True) ; ou2 → ("2", False) ; corners_ou105 → ("10.5", True). None = nieznany klucz."""
    if not re.fullmatch(r"\d+", digits or ""):
        return None
    if len(digits) == 3 and digits.endswith(("25", "75")):
        return (digits[0] + "." + digits[1:], True)
    if len(digits) >= 2:
        return (digits[:-1] + "." + digits[-1], True)
    return (digits, False)

def fmt_line(line):
    """„2.5” → wzorzec dopasowujący 2.5 / 2,5 ; „2” → 2 albo 2.0/2,0, ale nie 2.5."""
    if "." in line:
        a, b = line.split(".")
        return r"%s[.,]%s(?!\d)" % (re.escape(a), re.escape(b))
    return r"%s(?:[.,]0)?(?![.,]?\d)" % re.escape(line)

def _order_number(key):
    try:
        value = float(ORDER.get(key))
    except (TypeError, ValueError):
        return None
    return value if value > 1 else None

def odds_ok(displayed, wanted):
    """Bramka kursu. Wyższy albo równy → tak. Niższy:
    - zlecenie niesie `oddsFloor` (próg opłacalności po podatku, liczony przez LasVegas
      z modelu) → bierz każdy kurs ≥ progu, byle spadek nie przekraczał 8 % (większy
      to częściej inny rynek albo linia niż ruch ceny); kurs pod progiem → nie, nawet
      gdy spadł o 1 %;
    - zlecenie bez progu (kupon kliknięty ręcznie, AKO) → stara tolerancja 2 %.
    Minimum reguły (`minOdds`) obowiązuje zawsze."""
    try:
        shown, asked = float(displayed), float(wanted)
    except (TypeError, ValueError):
        return False
    rule_min = _order_number("minOdds")
    if rule_min is not None and shown < rule_min:
        return False
    if shown >= asked:
        return True
    floor = _order_number("oddsFloor")
    if floor is not None:
        return shown >= floor and shown >= asked * 0.92
    return shown >= asked * 0.98

def parse_amount(text):
    m = re.search(r"(\d[\d\s ]*[.,]\d{2})", str(text or ""))
    if not m:
        return None
    raw = m.group(1).replace(" ", "").replace(" ", "").replace(",", ".")
    try:
        return float(raw)
    except ValueError:
        return None

def parse_odds(text):
    """Kurs z kuponu/przycisku: 1.8, 2,05, 1 015,5, 1000 (nie wymaga dokładnie 2 cyfr po przecinku)."""
    m = re.search(r"(\d[\d\s\u00a0]*(?:[.,]\d{1,2})?)", str(text or ""))
    if not m:
        return None
    raw = m.group(1).replace(" ", "").replace("\u00a0", "").replace(",", ".")
    try:
        v = float(raw)
        return v if v > 0 else None
    except ValueError:
        return None

def balance_insufficient(before):
    if before is None or os.environ.get("LV_PLACE_SKIP_LOGIN") == "1":
        return False
    try:
        stake = float(ORDER.get("stake") or 0)
    except (TypeError, ValueError):
        return False
    return stake > 0 and (float(before) + 1e-6) < stake

def stake_text(stake):
    """10 → „10,00”; 10.68 → „10,68” (format kwot na przyciskach/kuponach)."""
    return ("%.2f" % float(stake)).replace(".", ",")

def click_by_text(pattern, tag="button"):
    return js_bool(
        "(() => { const re = new RegExp(%s, 'i'); const b = [...document.querySelectorAll('%s')]"
        ".find(e => re.test((e.innerText || e.textContent || '').trim()) && e.getBoundingClientRect().width > 0);"
        " if (!b) return false; b.click(); return true; })()" % (json.dumps(pattern), tag)
    )

def dismiss_overlays():
    for label in ("^Akceptuj wszystkie", "^Akceptuję", "^Zgadzam się", "^Akceptuj$"):
        if click_by_text(label):
            time.sleep(0.6)
            break
    js_bool("(() => { const b = document.querySelector('#onetrust-accept-btn-handler'); if (b && b.getBoundingClientRect().width > 0) { b.click(); return true; } return false; })()")
    if js_bool("!!document.querySelector('sts-welcome-screen')"):
        click_by_text("Kontynuuj jako go")
        time.sleep(0.6)
        js_bool("(() => { const w = document.querySelector('sts-welcome-screen'); if (w) w.remove(); return true; })()")
    # Rejestr znanych okien z LasVegas (agent-config → overlays.<slug>), jak w lv-login.py.
    path = os.environ.get("LV_AGENT_CONFIG_FILE", "")
    entries = []
    if path:
        try:
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
            entries = ((data.get("overlays") or {}).get(SLUG) or []) if isinstance(data, dict) else []
        except (OSError, ValueError):
            entries = []
    for e in entries:
        if not isinstance(e, dict):
            continue
        action, selector, text = e.get("action") or "click", e.get("selector"), e.get("buttonText")
        if action == "escape":
            try:
                press_key("Escape")
            except Exception:
                pass
        elif selector and action == "remove":
            js_bool("(() => { const n = document.querySelectorAll(%s); n.forEach(x => x.remove()); return n.length > 0; })()" % json.dumps(selector))
        elif selector:
            js_bool("(() => { const x = document.querySelector(%s); if (!x || x.getBoundingClientRect().width === 0) return false; x.click(); return true; })()" % json.dumps(selector))
        elif text:
            click_by_text(text, "button, a, [role=button]")

def pump_frames(times=8, pause=0.6, ready_expr=None):
    """Superbet wstawia karty rynków przez IntersectionObserver + requestAnimationFrame,
    a w oknie agenta (bez fokusu) klatki nie powstają same: `.e2e-market` zostaje 0
    i skrypt padał na event_page_not_rendered (24.10: 3 zlecenia oddane modelowi).
    Zrzut ekranu zmusza kompozytor do klatki — playbook Superbet, Krok 3: 0 → 21 kart."""
    for _ in range(times):
        try:
            cdp("Page.captureScreenshot", format="png", captureBeyondViewport=False)
        except Exception:
            pass
        if ready_expr and js_bool(ready_expr):
            return True
        time.sleep(pause)
    return bool(ready_expr) and js_bool(ready_expr)

def open_page(url, ready_expr, timeout=20, pump=False):
    """goto → (czarna/zawieszona karta) reload → nowa karta. STS po nawigacji ze
    strony meczu na /szukaj potrafi zostać z czarnym ekranem bez DOM (17.09)."""
    for attempt in range(3):
        try:
            if attempt == 0:
                goto_url(url)
            elif attempt == 1:
                js_bool("(() => { location.reload(); return true; })()")
            else:
                new_tab(url)
            wait_for_load(20)
        except Exception:
            pass
        dismiss_overlays()
        if pump and pump_frames(ready_expr=ready_expr):
            return True
        if wait_until(ready_expr, timeout):
            return True
    return False

def error_texts():
    txt = js_str(
        "[...document.querySelectorAll('[role=alert], [class*=error], [class*=alert], [class*=toast], [class*=notification], [class*=snackbar]')]"
        ".filter(e => e.getBoundingClientRect().width > 0).map(e => (e.innerText || '').trim()).filter(Boolean).slice(0, 6).join(' | ')"
    )
    return txt[:400]

def classify_error(txt):
    t = (txt or "").lower()
    if "limit czasu gry" in t or "limit czasu" in t:
        return ("failed", "bookmaker_limit")
    if "minimaln" in t and "stawk" in t:
        return ("skipped", "bookmaker_limit")
    if "maksymaln" in t and "stawk" in t:
        return ("skipped", "bookmaker_limit")
    if "niewystarczaj" in t or "brak środków" in t or "brak srodkow" in t or "doładuj" in t:
        return ("skipped", "insufficient_balance")
    if "zaloguj" in t and "sesj" in t:
        return ("failed", "not_logged_in")
    return None

def wanted_selection(market=None, outcome=None):
    """Rynek/wynik zlecenia (albo nogi AKO) → (rodzina, linia, strona). Rodzina: 1x2 | ou | corners | btts | inne."""
    market = str((ORDER.get("market") if market is None else market) or "")
    outcome = str((ORDER.get("outcome") if outcome is None else outcome) or "")
    if market == "1x2":
        return ("1x2", None, {"home": "1", "draw": "X", "away": "2"}.get(outcome))
    m = re.fullmatch(r"ou(\d+)", market)
    if m:
        dec = decode_line(m.group(1))
        return ("ou", dec, "under" if outcome == "under" else "over" if outcome == "over" else None)
    m = re.fullmatch(r"corners_ou(\d+)", market)
    if m:
        dec = decode_line(m.group(1))
        side = "under" if outcome in ("corners_under", "under") else "over" if outcome in ("corners_over", "over") else None
        return ("corners", dec, side)
    if market == "btts":
        return ("btts", None, "yes" if outcome in ("yes", "btts_yes") else "no" if outcome in ("no", "btts_no") else None)
    return ("other", None, None)

# ---------------- STS ----------------
STS_HOME = "https://www.sts.pl"

def sts_logged_in():
    return js_bool("(() => { const t = document.body ? document.body.innerText : ''; return /Depozyt\\s*\\d+[.,]\\d{2}/.test(t); })()")

def sts_balance():
    raw = js_str("(() => { const m = (document.body ? document.body.innerText : '').match(/Depozyt\\s*([\\d\\s\\u00a0]*\\d,\\d{2})/); return m ? m[1] : ''; })()")
    return parse_amount(raw)

# Strona meczu gotowa = jest choć jeden blok rynku. NIE próg „> 3”: mecze dalekie
# (Puchar Polski) mają tylko 2–3 rynki i dawały fałszywe event_page_not_rendered (24.09).
STS_EVENT_READY = "document.querySelectorAll('bo-match-detail-market-wrapper').length > 0"

def sts_desktop_viewport():
    # Okno agenta wstaje węższe niż --window-size (09.10 na Waylandzie: 750 px), a STS
    # poniżej ~768 px przełącza się na kupon mobilny: bez prawej kolumny, bez `Postaw`
    # w treści strony. Klik w kurs dodawał nogę, a skrypt jej nie widział
    # (selection_not_added) i nogi zostawały na kuponie — groźba AKO.
    try:
        cdp("Emulation.setDeviceMetricsOverride", width=1400, height=900, deviceScaleFactor=1, mobile=False)
    except Exception:
        pass
    time.sleep(0.5)

STS_TILE_SELECTOR = 'a[href*="/kursy/"]'
STS_TILE_LIMIT = 80

STS_NON_FOOTBALL_RE = re.compile(
    r"\b(?:"
    r"esport\w*|e\s+sport\w*|pilka\s+reczna|pilka\s+wodna|handball|"
    r"koszykowka|basketball|siatkowka|volleyball|hokej|hockey|"
    r"tenis|tennis|futsal|rugby|baseball|krykiet|cricket|"
    r"snooker|darts?|badminton|boks|boxing|mma|golf|unihokej"
    r")\b"
)

def sts_tile_ok(href, text):
    # Esporty („B Dortmund (Bjela)”) i inne dyscypliny klubów wielosekcyjnych
    # (piłka ręczna PSG/Barcelona, koszykówka Real/Barcelona) też pasują po nazwach.
    return (
        "/kursy/" in href
        and "%28" not in href
        and "(" not in href
        and not STS_NON_FOOTBALL_RE.search(text)
    )

def search_tiles(selector, limit):
    expr = ("[...document.querySelectorAll(%s)].slice(0, %d)"
            ".map(a => ({href: a.getAttribute('href') || '', text: (a.innerText || '').replace(/\\s+/g, ' ')}))"
            ) % (json.dumps(selector), limit)
    return js_val(expr) or []

def best_event_href(selector, home, away, href_ok, tiles=None, limit=STS_TILE_LIMIT):
    """Kafel wyniku z największym pokryciem nazw OBU drużyn (team_coverage)."""
    if tiles is None:
        tiles = search_tiles(selector, limit)
    href, _ = pick_best_tile(tiles, home, away, href_ok)
    return href

def sts_tile_href(home, away, tiles=None):
    return best_event_href(STS_TILE_SELECTOR, home, away, sts_tile_ok, tiles=tiles)

def sts_open_event(home=None, away=None):
    global SEARCH_TRACE
    step("navigate")
    home = ORDER.get("homeTeam", "") if home is None else home
    away = ORDER.get("awayTeam", "") if away is None else away
    SEARCH_TRACE = []
    href = ""
    # Wyszukiwarka przez adres (/szukaj?s=<token>) — deterministyczna, bez pola i Enter
    # (playbook STS „Wyszukiwarka”, 6/6 meczów 24.09 i 10/10 09.10).
    for query in search_queries(home, away):
        last_tiles = 0
        last_score = 0
        try:
            goto_url(STS_HOME + "/szukaj?s=" + query)
            wait_for_load(20)
        except Exception:
            pass
        dismiss_overlays()
        deadline = time.time() + 12
        while time.time() < deadline and not href:
            tiles = search_tiles(STS_TILE_SELECTOR, STS_TILE_LIMIT)
            last_tiles = len(tiles)
            href, last_score = pick_best_tile(tiles, home, away, sts_tile_ok)
            if not href and last_tiles > 0:
                # Kafle są, ale żaden nie pasuje — dajemy 6 s na doczytanie listy
                # (wcześniej 3 s ucinało wolne renderowanie i fałszywie kończyło
                # zapytanie). Dopiero potem następne słowo.
                deadline = min(deadline, time.time() + 6)
            if not href:
                time.sleep(0.6)
        SEARCH_TRACE.append({"query": query, "tiles": last_tiles, "score": last_score})
        if href:
            break
    if not href:
        return "event_not_found"
    if not open_page(href if href.startswith("http") else STS_HOME + href, STS_EVENT_READY, 25):
        return "event_page_not_rendered"
    time.sleep(1.5)
    title = norm(js_str("document.title"))
    if STS_NON_FOOTBALL_RE.search(title) or not team_coverage(title, home, away):
        return "event_title_mismatch"
    dismiss_overlays()
    return None

def sts_slip_legs():
    """Nogi na kuponie (bs-betslip-desktop). -1 = brak kuponu desktop (układ mobilny)."""
    n = js_val("(() => { const s = document.querySelector('bs-betslip-desktop'); return s ? s.querySelectorAll('bs-betslip-event').length : -1; })()")
    return int(n) if isinstance(n, (int, float)) else -1

def sts_slip_events():
    """Tekst każdej nogi kuponu (bs-betslip-event), znormalizowany — AKO sprawdza nogi po kolei."""
    v = js_val("(() => { const s = document.querySelector('bs-betslip-desktop'); return s ? [...s.querySelectorAll('bs-betslip-event')].map(e => (e.innerText || '').replace(/\\s+/g, ' ')) : []; })()")
    return [norm(t) for t in v] if isinstance(v, list) else []

def sts_total_odds():
    """„Kurs całkowity” z kuponu (AKO: iloczyn nóg liczony przez STS)."""
    raw = js_str("(() => { const s = document.querySelector('bs-betslip-desktop'); const m = ((s ? s.innerText : '') || '').match(/Kurs ca\\u0142kowity\\s*([\\d\\s\\u00a0]*\\d(?:[.,]\\d{1,2})?)/); return m ? m[1] : ''; })()")
    return parse_odds(raw)

def sts_slip_text():
    return js_str("(() => { const s = document.querySelector('bs-betslip-desktop'); return s ? s.innerText.replace(/\\s+/g, ' ').slice(0, 600) : ''; })()")

def sts_clear_slip():
    # Nogi z poprzednich biegów (także z INNYCH meczów — nie widać ich jako zaznaczonych
    # kursów na tej stronie): X przy nodze to `.icon-close` w bs-betslip-event. Gdy to
    # nie pomaga — szkic kuponu w localStorage + reload (playbook STS, krok 4.0).
    for _ in range(15):
        if sts_slip_legs() <= 0:
            break
        js_bool("(() => { const x = document.querySelector('bs-betslip-desktop bs-betslip-event button.only-icon .icon-close'); if (!x) return false; x.closest('button').click(); return true; })()")
        time.sleep(0.8)
    if sts_slip_legs() != 0:
        js_bool("(() => { try { localStorage.removeItem('betslip-cache'); } catch (e) {} location.reload(); return true; })()")
        wait_for_load(25)
        wait_until(STS_EVENT_READY, 25)
        sts_desktop_viewport()
        dismiss_overlays()
    return sts_slip_legs() == 0

def sts_market_header(family, dec):
    if family == "1x2":
        return r"^Mecz$"
    if family == "ou":
        return r"^Liczba goli \(z możliwym zwrotem\)$" if not dec[1] else r"^Liczba goli$"
    if family == "corners":
        return r"^Liczba rzutów rożnych( \(z możliwym zwrotem\))?$" if not dec[1] else r"^Liczba rzutów rożnych$"
    if family == "btts":
        return r"^Obie drużyny - strzelą gola$"
    return None

def sts_button_pattern(family, dec, side):
    if family == "1x2":
        return r"^%s\s" % re.escape(side)
    if family in ("ou", "corners"):
        line = fmt_line(dec[0])
        return (r"^(-\s?|Poniżej\s+)" if side == "under" else r"^(\+\s?|Powyżej\s+)") + line + r"\s"
    if family == "btts":
        return r"^tak\s" if side == "yes" else r"^nie\s"
    return None

def sts_find_button(header_re, label_re):
    """Zwraca {label, odds, index} przycisku w bloku rynku; rozwija zwinięty blok raz."""
    finder = """(() => {
      const hre = new RegExp(%s); const lre = new RegExp(%s, 'i');
      const vis = e => e.getBoundingClientRect().width > 0;
      const w = [...document.querySelectorAll('bo-match-detail-market-wrapper')].find(w => hre.test(((w.querySelector('.market-tile-header__name') || {}).innerText || '').trim()));
      if (!w) return {missing: 'wrapper', headers: [...document.querySelectorAll('.market-tile-header__name')].map(h => h.innerText.trim()).slice(0, 80)};
      let btns = [...w.querySelectorAll('button.odds-button__container')].filter(vis);
      if (btns.length === 0) { w.scrollIntoView({block: 'center'}); const h = w.querySelector('.market-tile-header__actions button') || w.querySelector('.market-tile-header'); if (h) h.click(); return {expanded: true}; }
      const labels = btns.map(b => (b.getAttribute('aria-label') || b.innerText || '').trim());
      const idx = labels.findIndex(l => lre.test(l));
      if (idx < 0) return {missing: 'button', labels};
      const m = labels[idx].match(/(\\d+[.,]\\d+)\\s*$/);
      w.setAttribute('data-lv-target', '1'); btns[idx].setAttribute('data-lv-pick', '1');
      return {label: labels[idx], odds: m ? parseFloat(m[1].replace(',', '.')) : null};
    })()""" % (json.dumps(header_re), json.dumps(label_re))
    # Strona meczu doładowuje bloki rynków po kilka sekund (09.10: „Mecz, Podwójna szansa”
    # tuż po wejściu) — brak bloku to porażka dopiero po 12 s.
    deadline = time.time() + 12
    expanded = 0
    while True:
        res = js_val(finder)
        if isinstance(res, dict) and res.get("expanded") and expanded < 3:
            expanded += 1
            time.sleep(1.2)
            continue
        if isinstance(res, dict) and res.get("missing") == "wrapper" and time.time() < deadline:
            time.sleep(1.0)
            continue
        return res if not (isinstance(res, dict) and res.get("expanded")) else {"missing": "button", "labels": []}

def sts_slip_matches(label):
    """Jedna noga na kuponie i jest NASZA: obie drużyny + linia/wynik z etykiety przycisku."""
    if sts_slip_legs() != 1:
        return False
    slip = norm(sts_slip_text())
    pick = re.sub(r"\s+", " ", norm(re.sub(r"\s*\d+[.,]\d+\s*$", "", label or "")))
    return (text_has_team(slip, ORDER.get("homeTeam", "")) and text_has_team(slip, ORDER.get("awayTeam", ""))
            and (not pick or pick in slip))

def sts_click_pick(label):
    js_bool("(() => { const b = document.querySelector('[data-lv-pick=\"1\"]'); if (!b) return false; b.scrollIntoView({block: 'center'}); b.click(); return true; })()")
    deadline = time.time() + 8
    while time.time() < deadline:
        if sts_slip_matches(label):
            return True
        time.sleep(0.4)
    return False

STS_STAKE_INPUT = "bs-betslip-desktop input[inputmode=\"decimal\"], #Stawka"

def sts_set_stake(stake):
    js_bool("""(() => { const inp = document.querySelector('%s'); if (!inp) return false;
      const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value').set;
      setter.call(inp, ''); inp.dispatchEvent(new Event('input', {bubbles: true})); inp.focus(); return true; })()""" % STS_STAKE_INPUT)
    type_text(stake_text(stake) if float(stake) != int(float(stake)) else str(int(float(stake))))
    js_bool("""(() => { const inp = document.querySelector('%s'); if (!inp) return false;
      inp.dispatchEvent(new Event('change', {bubbles: true})); inp.blur(); return true; })()""" % STS_STAKE_INPUT)
    want = re.escape(stake_text(stake))
    # Etykieta „Postaw …” odświeża się z opóźnieniem (~1 s) — czytaj ponownie, nie ufaj pierwszemu odczytowi.
    if wait_until("/Postaw\\s+%s\\s*z/.test(document.body.innerText)" % want, 6):
        return True
    if os.environ.get("LV_PLACE_SKIP_LOGIN") == "1":
        # Gość (test na sucho): zamiast „Postaw” jest „Zaloguj się”, kwotę pokazuje podsumowanie kuponu.
        return bool(re.search(r"Stawka\s+%s\s*z" % want, sts_slip_text()))
    return False

def sts_ticket_from_network():
    try:
        events = drain_events()
    except Exception:
        return None
    reqs = []
    for ev in events or []:
        if not isinstance(ev, dict):
            continue
        if ev.get("method") == "Network.responseReceived":
            p = ev.get("params", {})
            url = str(p.get("response", {}).get("url", ""))
            status = int(p.get("response", {}).get("status") or 0)
            if re.search(r"bet|coupon|ticket|slip|kupon", url, re.I) and 200 <= status < 300:
                reqs.append(p.get("requestId"))
    for rid in reversed(reqs):
        try:
            body = cdp("Network.getResponseBody", requestId=rid).get("body", "")
        except Exception:
            continue
        # Numer kuponu STS ma 18 cyfr (np. NNN NNN NNN NNN NNN NNN); krótsze liczby
        # w odpowiedzi to znaczniki czasu (13 cyfr) i identyfikatory zdarzeń.
        m = re.search(r"(?<!\d)(\d{18})(?!\d)", str(body))
        if m:
            return m.group(1)
    return None

def sts_ticket_from_modal(stake):
    """Numer z modala „Kupon w grze” najnowszego kuponu (10/10 kuponów 09.10). Kupon
    musi mieć NASZĄ stawkę i oba zespoły — inaczej to sąsiedni kupon i lepiej „-”."""
    step("ticket")
    try:
        goto_url(STS_HOME + "/moje-zaklady/w-grze")
        wait_for_load(20)
    except Exception:
        return None
    # Lista renderuje się leniwie.
    if not wait_until("!!document.querySelector('.my-bets-ticket-header-actions')", 20, 1.0):
        return None
    js_bool("(() => { const a = document.querySelector('.my-bets-ticket-header-actions'); const b = a.querySelector('button, a, [role=button]') || a; b.click(); return true; })()")
    deadline = time.time() + 12
    while time.time() < deadline:
        # Tylko treść modala — lista kuponów pod nim ma stawki i drużyny SĄSIEDNICH kuponów.
        txt = js_str("(() => { const b = document.querySelector('.modal-content__body'); const m = b && (b.closest('sds-overlay-container') || b.parentElement); return m ? m.innerText : ''; })()")
        m = re.search(r"szczegoly/(\d{18})", js_str("location.href"))
        mm = re.search(r"Numer kuponu\s*([\d\s\u200b\u200d\u00a0]{18,40})", txt)
        num = m.group(1) if m else (re.sub(r"\D", "", mm.group(1)) if mm else "")
        if num and txt:
            t = norm(txt)
            if (re.search(r"Stawka\s+%s\s*z" % re.escape(stake_text(stake)), txt)
                    and text_has_team(t, ORDER.get("homeTeam", "")) and text_has_team(t, ORDER.get("awayTeam", ""))):
                return num
            return None
        time.sleep(1.0)
    return None

def sts_place():
    step("place")
    try:
        cdp("Network.enable")
        drain_events()
    except Exception:
        pass
    before = sts_balance()
    place_btn_js = "(() => { const b = [...document.querySelectorAll('button')].find(b => /^\\s*Postaw\\s+[\\d\\s]*\\d,\\d{2}/.test(b.innerText) && b.getBoundingClientRect().width > 0 && !b.disabled); if (!b) return false; b.click(); return true; })()"
    if not js_bool(place_btn_js):
        return out("failed", "ui_error", "brak aktywnego przycisku Postaw", balanceBefore=before)
    deadline = time.time() + 15
    confirmed = False
    err = ""
    accepted_odds = None
    resubmitted = False
    while time.time() < deadline:
        txt = body_text()
        # NIE „Kurs całkowity” — ten napis stoi na kuponie zawsze, także przed kliknięciem
        # (playbook STS: kryterium = „Przyjęliśmy Twój kupon!” ORAZ spadek salda).
        if re.search(r"Przyjęliśmy Twój kupon|Kupon przyjęty|zakład przyjęty", txt, re.I):
            confirmed = True
            break
        err = error_texts()
        if err and classify_error(err):
            break
        # Dialog zmiany kursu: akceptuj tylko w bramce kursu; po akceptacji zapisz
        # nowy kurs (żeby commit go nie nadpisał starym) i w razie potrzeby dokliknij Postaw.
        if re.search(r"kurs.*zmieni", txt, re.I) and re.search(r"Akceptuj", txt):
            new_odds = parse_odds(js_str("(() => { const m = document.body.innerText.match(/nowy kurs[^\\d]*(\\d+[.,]\\d+)/i); return m ? m[1] : ''; })()")) or sts_total_odds()
            if new_odds and odds_ok(new_odds, ORDER.get("odds")):
                click_by_text("^Akceptuj")
                accepted_odds = new_odds
                time.sleep(0.8)
                if not resubmitted and not re.search(r"Przyjęliśmy Twój kupon|Kupon przyjęty|zakład przyjęty", body_text(), re.I):
                    if js_bool(place_btn_js):
                        resubmitted = True
            else:
                click_by_text("^(Anuluj|Odrzuć)")
                sts_clear_slip()
                return out("skipped", "odds_drift", "kurs %s → %s przy potwierdzeniu" % (ORDER.get("odds"), new_odds), balanceBefore=before)
        time.sleep(0.7)
    stake = float(ORDER.get("stake") or 0)
    # Saldo w nagłówku odświeża się z opóźnieniem 5–6 s (playbook STS, krok 6.3).
    after = sts_balance()
    settle = time.time() + 8
    while confirmed and time.time() < settle and before is not None and (after is None or before - after < stake * 0.5):
        time.sleep(1.0)
        after = sts_balance()
    dropped = before is not None and after is not None and (before - after) >= stake * 0.5
    ticket = sts_ticket_from_network() if (confirmed or dropped) else None
    if confirmed or dropped:
        js_bool("(() => { const x = [...document.querySelectorAll('button.only-icon')].find(b => b.closest('[class*=modal], [class*=dialog]')); if (x) x.click(); return true; })()")
        if not ticket:
            ticket = sts_ticket_from_modal(stake)
        extra = {"actualOdds": accepted_odds} if accepted_odds is not None else {}
        return out("placed", None, None, ticketId=ticket, balanceBefore=before, balanceAfter=after, **extra)
    if err:
        kind = classify_error(err) or ("failed", "ui_error")
        return out(kind[0], kind[1], err[:300], balanceBefore=before, balanceAfter=after)
    return out("failed", "unknown_after_click", "brak potwierdzenia, saldo bez zmian", balanceBefore=before, balanceAfter=after)

def sts_prepare():
    family, dec, side = wanted_selection()
    if family == "other" or (family in ("ou", "corners") and dec is None) or side is None:
        return out("needs_model", "unsupported_market", "rynek %s/%s poza skryptem" % (ORDER.get("market"), ORDER.get("outcome")))
    sts_desktop_viewport()
    nav = sts_open_event()
    if nav == "event_not_found":
        return out("needs_model", "event_not_found", "wyszukiwarka STS nie zwróciła kafla z obiema drużynami (%s)" % search_trace_summary(SEARCH_TRACE))
    if nav:
        return out("needs_model", "navigation_failed", nav)
    # open_page bywa zmuszony do nowej karty — emulacja okna jest per karta.
    sts_desktop_viewport()
    step("login")
    if not sts_logged_in() and os.environ.get("LV_PLACE_SKIP_LOGIN") != "1":
        return out("not_logged_in", "not_logged_in", "brak Depozyt na stronie meczu")
    before = sts_balance()
    if balance_insufficient(before):
        return out("skipped", "insufficient_balance", "saldo %.2f zł < stawka %.2f zł" % (before, float(ORDER.get("stake") or 0)), balanceBefore=before)
    step("clear_slip")
    if not wait_until("!!document.querySelector('bs-betslip-desktop')", 10):
        return out("needs_model", "betslip_layout_unknown", "brak kuponu bs-betslip-desktop po wymuszeniu okna 1400 px", balanceBefore=before)
    # ZAWSZE do zera — nogi innych meczów nie są widoczne jako zaznaczone kursy na tej stronie.
    if not sts_clear_slip():
        return out("needs_model", "betslip_not_empty", "kupon ma %s nóg z poprzednich biegów i nie dał się wyczyścić" % sts_slip_legs(), balanceBefore=before)
    res = sts_prepare_selection(family, dec, side, before)
    # Zlecenie nie idzie dalej skryptem — kupon nie może zostać z naszą nogą (następne
    # zlecenie albo model zbudowałyby na nim AKO).
    if res.get("state") != "ready":
        sts_clear_slip()
    return res

def sts_prepare_selection(family, dec, side, before):
    step("market")
    found = sts_find_button(sts_market_header(family, dec), sts_button_pattern(family, dec, side))
    if not isinstance(found, dict) or found.get("missing"):
        if isinstance(found, dict) and found.get("missing") == "button":
            lines = ", ".join(str(l) for l in (found.get("labels") or [])[:12])
            return out("skipped", "line_not_found", "dostępne: %s" % lines, balanceBefore=before)
        headers = ", ".join((found or {}).get("headers", [])[:12]) if isinstance(found, dict) else ""
        return out("needs_model", "market_not_found", "brak bloku rynku; nagłówki: %s" % headers, balanceBefore=before)
    displayed = found.get("odds")
    if displayed is None:
        return out("needs_model", "odds_unreadable", "etykieta: %s" % found.get("label"), balanceBefore=before)
    if not odds_ok(displayed, ORDER.get("odds")):
        return out("skipped", "odds_drift", "kurs %s → %s" % (ORDER.get("odds"), displayed), balanceBefore=before)
    step("select")
    if not sts_click_pick(found.get("label")):
        legs = sts_slip_legs()
        return out("needs_model", "selection_not_added", "klik w %s: na kuponie %s nóg, kupon: %s" % (found.get("label"), legs, sts_slip_text()[:200]), balanceBefore=before)
    step("stake")
    if not sts_set_stake(ORDER.get("stake")):
        if not sts_set_stake(ORDER.get("stake")):
            return out("needs_model", "stake_not_applied", "przycisk Postaw nie pokazuje %s zł" % stake_text(ORDER.get("stake")), balanceBefore=before)
    step("verify")
    slip = sts_slip_text()
    if not sts_slip_matches(found.get("label")):
        return out("needs_model", "betslip_multiple_legs", "nóg na kuponie: %s" % sts_slip_legs(), balanceBefore=before, slip=slip)
    return out("ready", None, None, actualOdds=displayed, actualStake=float(ORDER.get("stake")), balanceBefore=before,
               slip=slip, label=found.get("label"))

def sts_commit():
    step("recheck")
    sts_desktop_viewport()
    if not sts_logged_in():
        return out("not_logged_in", "not_logged_in", "sesja wygasła przed kliknięciem")
    want = re.escape(stake_text(ORDER.get("stake")))
    if not js_bool("/Postaw\\s+%s\\s*z/.test(document.body.innerText)" % want):
        return out("needs_model", "stake_not_applied", "przed kliknięciem przycisk nie pokazuje %s zł" % stake_text(ORDER.get("stake")))
    label = js_str("(() => { const b = document.querySelector('.odds-button__container--selected'); return b ? (b.getAttribute('aria-label') || b.innerText || '').trim() : ''; })()")
    if not sts_slip_matches(label):
        return out("needs_model", "betslip_multiple_legs", "przed kliknięciem nóg na kuponie: %s" % sts_slip_legs())
    m = re.search(r"(\d+[.,]\d+)\s*$", label)
    displayed = float(m.group(1).replace(",", ".")) if m else sts_total_odds()
    if displayed is None:
        return out("needs_model", "odds_unreadable", "nie odczytano kursu z zaznaczonego przycisku ani z kuponu")
    if not odds_ok(displayed, ORDER.get("odds")):
        return out("skipped", "odds_drift", "kurs %s → %s tuż przed kliknięciem" % (ORDER.get("odds"), displayed))
    res = sts_place()
    if res.get("state") == "placed":
        if res.get("actualOdds") is None:
            res["actualOdds"] = displayed
        res["actualStake"] = float(ORDER.get("stake"))
        print("LV_PLACE_RESULT " + json.dumps(res, ensure_ascii=False))
    return res

# ---------------- STS: kupon AKO (taśma pewniaków) ----------------
# Nogi ze zlecenia (`legs`: eventId, market, outcome, odds, homeTeam, awayTeam) dodawane
# po kolei do JEDNEGO kuponu. AKO nigdy nie idzie do modelu (15 nóg ręcznie = za duże
# ryzyko pomyłki przy prawdziwych pieniądzach): porażka techniczna → `failed` z kodem
# przejściowym (serwer ponawia, max 3 próby), świadome pominięcie → `skipped`.

def ako_legs():
    legs = ORDER.get("legs")
    return [l for l in legs if isinstance(l, dict)] if isinstance(legs, list) else []

def ako_leg_tag(i, legs):
    leg = legs[i]
    return "noga %d/%d (%s – %s, %s/%s)" % (i + 1, len(legs), leg.get("homeTeam", "?"), leg.get("awayTeam", "?"),
                                           leg.get("market", "?"), leg.get("outcome", "?"))

def sts_ako_abort(state, reason, detail, before=None):
    # Kupon nie może zostać z częścią nóg — następne zlecenie zbudowałoby na nim AKO.
    sts_clear_slip()
    return out(state, reason, detail, balanceBefore=before)

def sts_slip_has_leg(home, away):
    return any(text_has_team(t, home) and text_has_team(t, away) for t in sts_slip_events())

def sts_prepare_ako():
    legs = ako_legs()
    picks = []
    for i, leg in enumerate(legs):
        family, dec, side = wanted_selection(leg.get("market"), leg.get("outcome"))
        if family == "other" or (family in ("ou", "corners") and dec is None) or side is None:
            return out("skipped", "unsupported_market", "%s poza skryptem" % ako_leg_tag(i, legs))
        picks.append((family, dec, side))
    if len(legs) < 2 or len({l.get("eventId") for l in legs}) != len(legs):
        return out("skipped", "market_mismatch", "kupon AKO wymaga ≥ 2 nóg z różnych meczów (nóg: %d)" % len(legs))
    sts_desktop_viewport()
    before = None
    shown = []
    for i, leg in enumerate(legs):
        family, dec, side = picks[i]
        home, away = leg.get("homeTeam", ""), leg.get("awayTeam", "")
        tag = ako_leg_tag(i, legs)
        nav = sts_open_event(home, away)
        if nav == "event_not_found":
            trace = search_trace_summary(SEARCH_TRACE)
            # Kafle są, ale żaden nie pasuje → niemal na pewno meczu nie ma w
            # ofercie STS. To NIE jest błąd techniczny: nie retryujemy całego
            # kuponu 3 razy. Brak jakichkolwiek kafli = problem z ładowaniem
            # wyszukiwarki, więc zostaje retryowalny `failed`.
            state, reason = classify_search_failure(SEARCH_TRACE)
            return sts_ako_abort(
                state, reason,
                "%s: %s (%s)" % (tag, "STS nie ma meczu w ofercie" if state == "skipped"
                                 else "wyszukiwarka STS nie zwróciła kafli", trace), before)
        if nav:
            return sts_ako_abort("failed", "navigation_failed", "%s: %s" % (tag, nav), before)
        sts_desktop_viewport()
        if i == 0:
            step("login")
            if not sts_logged_in() and os.environ.get("LV_PLACE_SKIP_LOGIN") != "1":
                return out("not_logged_in", "not_logged_in", "brak Depozyt na stronie meczu")
            before = sts_balance()
            if balance_insufficient(before):
                return out("skipped", "insufficient_balance", "saldo %.2f zł < stawka %.2f zł" % (before, float(ORDER.get("stake") or 0)), balanceBefore=before)
            step("clear_slip")
            if not wait_until("!!document.querySelector('bs-betslip-desktop')", 10):
                return out("failed", "page_error", "brak kuponu bs-betslip-desktop po wymuszeniu okna 1400 px", balanceBefore=before)
            if not sts_clear_slip():
                return out("failed", "page_error", "kupon ma %s nóg z poprzednich biegów i nie dał się wyczyścić" % sts_slip_legs(), balanceBefore=before)
        step("leg %d/%d market" % (i + 1, len(legs)))
        found = sts_find_button(sts_market_header(family, dec), sts_button_pattern(family, dec, side))
        if not isinstance(found, dict) or found.get("missing"):
            if isinstance(found, dict) and found.get("missing") == "button":
                labels = ", ".join(str(l) for l in (found.get("labels") or [])[:12])
                return sts_ako_abort("skipped", "line_not_found", "%s: dostępne %s" % (tag, labels), before)
            return sts_ako_abort("failed", "page_error", "%s: brak bloku rynku" % tag, before)
        displayed = found.get("odds")
        if displayed is None:
            return sts_ako_abort("failed", "page_error", "%s: kurs nieczytelny (%s)" % (tag, found.get("label")), before)
        step("leg %d/%d select" % (i + 1, len(legs)))
        js_bool("(() => { const b = document.querySelector('[data-lv-pick=\"1\"]'); if (!b) return false; b.scrollIntoView({block: 'center'}); b.click(); return true; })()")
        deadline = time.time() + 8
        while time.time() < deadline and not (sts_slip_legs() == i + 1 and sts_slip_has_leg(home, away)):
            time.sleep(0.4)
        if not (sts_slip_legs() == i + 1 and sts_slip_has_leg(home, away)):
            return sts_ako_abort("failed", "page_error", "%s: klik w %s — na kuponie %s nóg" % (tag, found.get("label"), sts_slip_legs()), before)
        shown.append(displayed)
    step("verify")
    total = sts_total_odds()
    product = 1.0
    for o in shown:
        product *= float(o)
    if total is None:
        total = round(product, 2)
    # Bramka 2 % na kursie ŁĄCZNYM: pojedyncza noga może drgnąć, liczy się wypłata kuponu.
    if not odds_ok(total, ORDER.get("odds")):
        return sts_ako_abort("skipped", "odds_drift", "kurs łączny %s → %s (nogi: %s)" % (ORDER.get("odds"), total, ", ".join(str(o) for o in shown)), before)
    step("stake")
    if not sts_set_stake(ORDER.get("stake")):
        if not sts_set_stake(ORDER.get("stake")):
            return sts_ako_abort("failed", "page_error", "przycisk Postaw nie pokazuje %s zł (kupon AKO?)" % stake_text(ORDER.get("stake")), before)
    if sts_slip_legs() != len(legs):
        return sts_ako_abort("failed", "page_error", "nóg na kuponie %s zamiast %d" % (sts_slip_legs(), len(legs)), before)
    return out("ready", None, None, actualOdds=total, actualStake=float(ORDER.get("stake")), balanceBefore=before,
               slip=sts_slip_text(), legOdds=shown)

def sts_commit_ako():
    legs = ako_legs()
    step("recheck")
    sts_desktop_viewport()
    if not sts_logged_in():
        return out("not_logged_in", "not_logged_in", "sesja wygasła przed kliknięciem")
    want = re.escape(stake_text(ORDER.get("stake")))
    if not js_bool("/Postaw\\s+%s\\s*z/.test(document.body.innerText)" % want):
        return sts_ako_abort("failed", "page_error", "przed kliknięciem przycisk nie pokazuje %s zł" % stake_text(ORDER.get("stake")))
    if sts_slip_legs() != len(legs) or not all(sts_slip_has_leg(l.get("homeTeam", ""), l.get("awayTeam", "")) for l in legs):
        return sts_ako_abort("failed", "page_error", "przed kliknięciem kupon nie jest naszym AKO (nóg: %s z %d)" % (sts_slip_legs(), len(legs)))
    total = sts_total_odds()
    if total is None:
        return sts_ako_abort("failed", "page_error", "nie odczytano kursu całkowitego z kuponu AKO tuż przed kliknięciem")
    if not odds_ok(total, ORDER.get("odds")):
        return sts_ako_abort("skipped", "odds_drift", "kurs łączny %s → %s tuż przed kliknięciem" % (ORDER.get("odds"), total))
    res = sts_place()
    if res.get("state") == "placed":
        if res.get("actualOdds") is None:
            res["actualOdds"] = total
        res["actualStake"] = float(ORDER.get("stake"))
        print("LV_PLACE_RESULT " + json.dumps(res, ensure_ascii=False))
    return res

# ---------------- Superbet ----------------
SB_HOME = "https://superbet.pl"

def sb_logged_in():
    return js_bool("(() => { try { const e = JSON.parse(localStorage.getItem('users:sessionExpire') || 'null'); if (e && e.value != null && Number.isFinite(Number(e.value)) && Number(e.value) <= Date.now()) return false; const u = JSON.parse(localStorage.getItem('user') || 'null'); if (u && u.value != null) return true; return !!(e && e.value && Number(e.value) > Date.now()); } catch (x) { return false; } })()")

def sb_balance():
    # Nagłówek: „… Wpłata PN <login> 123,45 PLN” — kwota i „PLN” to OSOBNE elementy,
    # więc szukamy w tekście całego nagłówka, nie w pojedynczym liściu (09.10: null).
    raw = js_str("(() => { const h = document.querySelector('header'); const m = h ? (h.innerText || '').match(/(\\d[\\d\\s\\u00a0]*[.,]\\d{2})\\s*(zł|PLN)/i) : null; return m ? m[1] : ''; })()")
    return parse_amount(raw)

def sb_desktop_viewport():
    # Okno agenta (941 px 19.09, 750 px 09.10) daje Superbetowi kupon mobilny: bez
    # .sds-betslip-desktop i .e2e-betslip-submit (playbook Superbet, Krok 3).
    try:
        cdp("Emulation.setDeviceMetricsOverride", width=1440, height=900, deviceScaleFactor=1, mobile=False)
    except Exception:
        pass
    time.sleep(0.5)

def sb_open_event():
    step("navigate")
    home, away = ORDER.get("homeTeam", ""), ORDER.get("awayTeam", "")
    href = ""
    # Wyszukiwarka przez adres (/wyszukaj?query=<token>) — ten sam wynik co pole
    # i Enter, bez zależności od pola. Tylko piłka nożna: koszykówka (Zastal – Legia)
    # i inne sporty mają ten sam format adresu.
    for query in search_queries(home, away):
        try:
            goto_url(SB_HOME + "/wyszukaj?query=" + query)
            wait_for_load(20)
        except Exception:
            pass
        dismiss_overlays()
        deadline = time.time() + 12
        while time.time() < deadline and not href:
            href = best_event_href('a.e2e-event-row, a[href*="/kursy/"]', home, away,
                                   lambda h, t: "/kursy/pilka-nozna/" in h)
            if not href:
                if js_bool("document.querySelectorAll('a.e2e-event-row').length > 0"):
                    deadline = min(deadline, time.time() + 3)
                time.sleep(0.6)
        if href:
            break
    if not href:
        return "event_not_found"
    if not open_page(href if href.startswith("http") else SB_HOME + href, "document.querySelectorAll('.e2e-market').length > 0", 25, pump=True):
        return "event_page_not_rendered"
    # Drużyny z h1 („Legia Warszawa vs Wisła Kraków: Kursy i Zakłady”) — document.title
    # bywał samym „🐴 Superbet Polska” (19.09: fałszywe event_title_mismatch).
    heading = norm(js_str("(document.querySelector('h1') || {}).innerText || document.title"))
    if not team_coverage(heading, home, away):
        return "event_title_mismatch"
    dismiss_overlays()
    return None

def sb_slip_legs():
    """Nogi na kuponie desktop. Pusty kupon bywa w ogóle bez .sds-betslip-desktop — to 0."""
    n = js_val("(() => { const s = document.querySelector('.sds-betslip-desktop'); if (s) return s.querySelectorAll('.betslip-selection-item').length; return document.querySelector('.e2e-betslip-empty-placeholder') || !document.querySelector('[class*=betslip]') ? 0 : -1; })()")
    return int(n) if isinstance(n, (int, float)) else -1

def sb_slip_has_legs():
    return sb_slip_legs() != 0

def sb_clear_slip():
    # Nogi z poprzednich biegów (także innych meczów): „Usuń” przy każdej nodze,
    # w odwodzie „wyczyść kupon” (.clear-button) z potwierdzeniem.
    for _ in range(15):
        if sb_slip_legs() <= 0:
            break
        js_bool("(() => { const b = document.querySelector('.sds-betslip-desktop .grouped-selection-item__delete'); if (!b) return false; b.click(); return true; })()")
        time.sleep(0.8)
    if sb_slip_legs() != 0:
        js_bool("(() => { const b = document.querySelector('.clear-button'); if (b) { b.click(); return true; } return false; })()")
        time.sleep(0.8)
        click_by_text("^(Usuń wszystk|Wyczyść|Tak, usuń)", "button")
        time.sleep(0.6)
    return sb_slip_legs() == 0

def sb_slip_matches(odds):
    """Jedna noga, obie drużyny i kurs klikniętego przycisku na kuponie."""
    if sb_slip_legs() != 1:
        return False
    slip = sb_slip_text()
    t = norm(slip)
    if not (text_has_team(t, ORDER.get("homeTeam", "")) and text_has_team(t, ORDER.get("awayTeam", ""))):
        return False
    shown = sb_slip_odds()
    return odds is None or shown is None or abs(shown - float(odds)) < 0.005

def sb_group_tab(family):
    return {"1x2": None, "ou": "^Gole$", "corners": "^Rzuty rożne$", "btts": "^Gole$"}.get(family)

def sb_market_name(family, dec):
    if family == "1x2":
        return r"^Mecz$"
    if family == "ou":
        return r"^Liczba goli$"
    if family == "corners":
        return r"^(Liczba rzutów rożnych|Rzuty rożne)$"
    if family == "btts":
        return r"^Obie drużyny strzelą( gola)?$"
    return None

def sb_odd_pattern(family, dec, side):
    """Wzorzec na „nazwa kursu | aria-label”: karty tabelaryczne (Liczba goli) nie
    mają nazwy kursu, tylko aria „Liczba goli, Poniżej 2.5 goli w meczu, współczynnik 1.97”."""
    if family == "1x2":
        return {"1": r"^1\s*\||wygra mecz|^1$", "X": r"^X\s*\||Remis|^X$", "2": r"^2\s*\||wygra mecz|^2$"}[side]
    if family in ("ou", "corners"):
        line = fmt_line(dec[0])
        return (r"(Poniżej|Mniej niż)\s+" if side == "under" else r"(Powyżej|Więcej niż)\s+") + line
    if family == "btts":
        return r"^tak\s*\||^tak$" if side == "yes" else r"^nie\s*\||^nie$"
    return None

def sb_find_odd(group_re, market_re, odd_re, side=None):
    if group_re:
        # Zakładki grup rynków („Gole”, „Rzuty rożne”…) — bez kliknięcia rynki tej grupy
        # w ogóle nie są w DOM. Od 10.10 to .sds-tabs-secondary-item (stary pasek
        # .sds-filter-bar zniknął → fałszywe market_not_found dla rożnych).
        js_bool("(() => { const re = new RegExp(%s, 'i'); const b = [...document.querySelectorAll('.sds-tabs-secondary-item, .sds-filter-bar__filter-container button')].find(b => re.test((b.innerText || '').trim())); if (!b) return false; b.scrollIntoView({block: 'center', inline: 'center'}); b.click(); return true; })()" % json.dumps(group_re))
        pump_frames(times=4, pause=0.4)
    finder = """(() => {
      const mre = new RegExp(%s, 'i'); const ore = new RegExp(%s, 'i'); const side = %s;
      const vis = e => e.getBoundingClientRect().width > 0;
      const markets = [...document.querySelectorAll('.e2e-market')].filter(m => mre.test(((m.querySelector('.e2e-market-name') || {}).innerText || '').trim()));
      if (markets.length === 0) return {missing: 'market', names: [...document.querySelectorAll('.e2e-market-name')].map(n => n.innerText.trim()).slice(0, 80)};
      const m = markets[0];
      const collapse = m.querySelector('.e2e-market-collapse');
      let odds = [...m.querySelectorAll('.e2e-market-odd')];
      if (odds.length === 0) odds = [...m.querySelectorAll('button.odd-button')];
      if (odds.length === 0 || !odds.some(vis)) { if (collapse) { collapse.scrollIntoView({block: 'center'}); collapse.click(); } const ex = m.querySelector('.e2e-expand-markets'); if (ex) ex.click(); return {expanded: true}; }
      const labelOf = o => { const b = o.matches('button') ? o : (o.querySelector('button') || o); const n = ((o.querySelector('.e2e-odd-name') || {}).innerText || '').trim(); return (n ? n + ' | ' : '') + (b.getAttribute('aria-label') || ''); };
      const labels = odds.map(labelOf);
      let idx = labels.findIndex(l => ore.test(l));
      // 1X2: „wygra mecz” pasuje do obu drużyn — rozstrzyga nazwa kursu (1/2) albo kolejność.
      if (side === '1' || side === '2') { const byName = odds.findIndex(o => ((o.querySelector('.e2e-odd-name') || {}).innerText || '').trim() === side); if (byName >= 0) idx = byName; else { const cands = odds.map((o, i) => [o, i]).filter(([o]) => /wygra mecz/i.test(labelOf(o))); if (cands.length === 2) idx = cands[side === '1' ? 0 : 1][1]; } }
      if (idx < 0) { const more = m.querySelector('.e2e-expand-markets'); if (more && vis(more)) { more.click(); return {expanded: true}; } return {missing: 'odd', names: labels.map(l => l.replace(/, współczynnik.*$/, '')).slice(0, 40)}; }
      const val = ((odds[idx].querySelector('.e2e-odd-value') || {}).innerText || '').trim();
      const btn = odds[idx].matches('button') ? odds[idx] : (odds[idx].querySelector('button') || odds[idx]);
      btn.setAttribute('data-lv-pick', '1');
      const ariaOdds = (btn.getAttribute('aria-label') || '').match(/współczynnik\\s+(\\d+[.,]\\d+)/);
      return {label: labels[idx].replace(/, współczynnik.*$/, ''), odds: parseFloat((val || (ariaOdds ? ariaOdds[1] : '')).replace(',', '.'))};
    })()""" % (json.dumps(market_re), json.dumps(odd_re), json.dumps(side))
    for _ in range(3):
        res = js_val(finder)
        if isinstance(res, dict) and res.get("expanded"):
            pump_frames(times=3, pause=0.4)
            continue
        return res
    return {"missing": "odd", "names": []}

def sb_click_pick(odds):
    js_bool("(() => { const b = document.querySelector('[data-lv-pick=\"1\"]'); if (!b) return false; b.scrollIntoView({block: 'center'}); b.click(); return true; })()")
    deadline = time.time() + 8
    while time.time() < deadline:
        if sb_slip_matches(odds):
            return True
        time.sleep(0.4)
    return False

def sb_set_stake(stake):
    try:
        fill_input('input[name="stake"]', ("%.2f" % float(stake)).rstrip("0").rstrip("."))
    except Exception:
        return False
    time.sleep(0.6)
    val = js_str("(() => { const i = document.querySelector('input[name=\"stake\"]'); return i ? String(i.value) : ''; })()")
    try:
        return abs(float(val.replace(",", ".")) - float(stake)) < 0.005
    except ValueError:
        return False

def sb_slip_text():
    return js_str("(() => { const s = document.querySelector('.sds-betslip-desktop, [class*=betslip-body]'); return s ? s.innerText.replace(/\\s+/g, ' ').slice(0, 600) : ''; })()")

def sb_slip_odds():
    return parse_odds(js_str("(() => { const s = document.querySelector('.sds-betslip-desktop, [class*=betslip-body]'); if (!s) return ''; const m = s.innerText.match(/KURS\\s*(\\d+[.,]\\d{1,2})/i); return m ? m[1] : ''; })()")) or None

def sb_ticket_from_list(stake):
    """Numer z „Moje zakłady” → Aktywne: [data-testid="ticket-list-item-<NNNN-XXXXXX>"]
    (modal „ZAKŁAD POSTAWIONY” numeru nie ma — playbook Superbet, Krok 6). Bierzemy
    pierwszy kupon z OBIEMA drużynami i naszą stawką; brak dopasowania = „-”."""
    step("ticket")
    try:
        goto_url(SB_HOME + "/moje-zaklady/otwarte")
        wait_for_load(20)
    except Exception:
        return None
    if not wait_until("!!document.querySelector('[data-testid^=\"ticket-list-item-\"]')", 20, 1.0):
        return None
    items = js_val("[...document.querySelectorAll('[data-testid^=\"ticket-list-item-\"]')].map(e => ({id: e.getAttribute('data-testid').replace('ticket-list-item-', ''), text: (e.innerText || '').replace(/\\s+/g, ' ')})).slice(0, 20)") or []
    want = re.escape(stake_text(stake)).replace(",", "[.,]")
    for it in items:
        t = norm(it.get("text", ""))
        if (re.fullmatch(r"[0-9A-Z]{4}-[0-9A-Z]{6}", it.get("id", "")) and re.search(want, it.get("text", ""))
                and text_has_team(t, ORDER.get("homeTeam", "")) and text_has_team(t, ORDER.get("awayTeam", ""))):
            return it["id"]
    return None

def sb_place():
    step("place")
    before = sb_balance()
    submit_js = "(() => { const b = document.querySelector('.e2e-betslip-submit'); if (!b || b.disabled) return false; b.click(); return true; })()"
    if not js_bool(submit_js):
        return out("failed", "ui_error", "brak aktywnego przycisku Postaw zakład", balanceBefore=before)
    deadline = time.time() + 15
    confirmed = False
    err = ""
    accepted_odds = None
    resubmitted = False
    while time.time() < deadline:
        txt = body_text()
        if re.search(r"ZAKŁAD POSTAWIONY|zakład został postawiony|kupon przyjęty|zakład przyjęty", txt, re.I):
            confirmed = True
            break
        err = error_texts()
        if err and classify_error(err):
            break
        if re.search(r"kurs.*zmieni", txt, re.I) and re.search(r"Akceptuj", txt):
            new_odds = sb_slip_odds()
            if new_odds and odds_ok(new_odds, ORDER.get("odds")):
                click_by_text("^Akceptuj")
                accepted_odds = new_odds
                time.sleep(0.8)
                if not resubmitted and not re.search(r"ZAKŁAD POSTAWIONY|zakład został postawiony|kupon przyjęty|zakład przyjęty", body_text(), re.I):
                    if js_bool(submit_js):
                        resubmitted = True
            else:
                click_by_text("^(Anuluj|Odrzuć)")
                sb_clear_slip()
                return out("skipped", "odds_drift", "kurs %s → %s przy potwierdzeniu" % (ORDER.get("odds"), new_odds), balanceBefore=before)
        time.sleep(0.7)
    stake = float(ORDER.get("stake") or 0)
    after = sb_balance()
    settle = time.time() + 8
    while confirmed and time.time() < settle and before is not None and (after is None or before - after < stake * 0.5):
        time.sleep(1.0)
        after = sb_balance()
    dropped = before is not None and after is not None and (before - after) >= stake * 0.5
    if confirmed or dropped:
        click_by_text("^(OK|Zamknij|Gotowe)")
        ticket = sb_ticket_from_list(stake)
        extra = {"actualOdds": accepted_odds} if accepted_odds is not None else {}
        return out("placed", None, None, ticketId=ticket, balanceBefore=before, balanceAfter=after, **extra)
    if err:
        kind = classify_error(err) or ("failed", "ui_error")
        return out(kind[0], kind[1], err[:300], balanceBefore=before, balanceAfter=after)
    return out("failed", "unknown_after_click", "brak potwierdzenia ZAKŁAD POSTAWIONY", balanceBefore=before, balanceAfter=after)

def sb_prepare():
    family, dec, side = wanted_selection()
    if family == "other" or (family in ("ou", "corners") and dec is None) or side is None:
        return out("needs_model", "unsupported_market", "rynek %s/%s poza skryptem" % (ORDER.get("market"), ORDER.get("outcome")))
    sb_desktop_viewport()
    nav = sb_open_event()
    if nav == "event_not_found":
        return out("needs_model", "event_not_found", "wyszukiwarka Superbet nie zwróciła meczu z obiema drużynami")
    if nav:
        return out("needs_model", "navigation_failed", nav)
    sb_desktop_viewport()
    step("login")
    if not sb_logged_in() and os.environ.get("LV_PLACE_SKIP_LOGIN") != "1":
        return out("not_logged_in", "not_logged_in", "localStorage.user bez sesji")
    before = sb_balance()
    if balance_insufficient(before):
        return out("skipped", "insufficient_balance", "saldo %.2f zł < stawka %.2f zł" % (before, float(ORDER.get("stake") or 0)), balanceBefore=before)
    step("clear_slip")
    # ZAWSZE do zera — nogi innych meczów nie są widoczne na stronie tego meczu.
    if not sb_clear_slip():
        return out("needs_model", "betslip_not_empty", "kupon ma %s nóg z poprzednich biegów i nie dał się wyczyścić" % sb_slip_legs(), balanceBefore=before)
    res = sb_prepare_selection(family, dec, side, before)
    # Zlecenie nie idzie dalej skryptem — nasza noga nie może zostać na kuponie (AKO).
    if res.get("state") != "ready":
        sb_clear_slip()
    return res

def sb_prepare_selection(family, dec, side, before):
    step("market")
    found = sb_find_odd(sb_group_tab(family), sb_market_name(family, dec), sb_odd_pattern(family, dec, side), side)
    if not isinstance(found, dict) or found.get("missing"):
        if isinstance(found, dict) and found.get("missing") == "odd":
            return out("skipped", "line_not_found", "dostępne: %s" % ", ".join((found.get("names") or [])[:12]), balanceBefore=before)
        names = ", ".join((found or {}).get("names", [])[:12]) if isinstance(found, dict) else ""
        return out("needs_model", "market_not_found", "brak rynku; nazwy: %s" % names, balanceBefore=before)
    displayed = found.get("odds")
    if displayed is None or displayed != displayed:
        return out("needs_model", "odds_unreadable", "etykieta: %s" % found.get("label"), balanceBefore=before)
    if not odds_ok(displayed, ORDER.get("odds")):
        return out("skipped", "odds_drift", "kurs %s → %s" % (ORDER.get("odds"), displayed), balanceBefore=before)
    step("select")
    if not sb_click_pick(displayed):
        return out("needs_model", "selection_not_added", "klik w %s: na kuponie %s nóg, kupon: %s" % (found.get("label"), sb_slip_legs(), sb_slip_text()[:200]), balanceBefore=before)
    step("stake")
    if not sb_set_stake(ORDER.get("stake")) and not sb_set_stake(ORDER.get("stake")):
        return out("needs_model", "stake_not_applied", "pole stawki nie przyjęło %s" % ORDER.get("stake"), balanceBefore=before)
    step("verify")
    slip = sb_slip_text()
    slip_odds = sb_slip_odds()
    if slip_odds is not None and not odds_ok(slip_odds, ORDER.get("odds")):
        return out("skipped", "odds_drift", "kurs na kuponie %s → %s" % (ORDER.get("odds"), slip_odds), balanceBefore=before, slip=slip)
    if not sb_slip_matches(None):
        return out("needs_model", "betslip_multiple_legs", "nóg na kuponie: %s" % sb_slip_legs(), balanceBefore=before, slip=slip)
    return out("ready", None, None, actualOdds=slip_odds or displayed, actualStake=float(ORDER.get("stake")), balanceBefore=before,
               slip=slip, label=found.get("label"))

def sb_commit():
    step("recheck")
    sb_desktop_viewport()
    if not sb_logged_in():
        return out("not_logged_in", "not_logged_in", "sesja wygasła przed kliknięciem")
    if not sb_slip_matches(None):
        return out("needs_model", "betslip_multiple_legs", "przed kliknięciem nóg na kuponie: %s" % sb_slip_legs())
    val = js_str("(() => { const i = document.querySelector('input[name=\"stake\"]'); return i ? String(i.value) : ''; })()")
    try:
        if abs(float(val.replace(",", ".")) - float(ORDER.get("stake"))) >= 0.005:
            return out("needs_model", "stake_not_applied", "pole stawki pokazuje %s" % val)
    except ValueError:
        return out("needs_model", "stake_not_applied", "pole stawki pokazuje %s" % val)
    displayed = sb_slip_odds()
    if displayed is None:
        return out("needs_model", "odds_unreadable", "nie odczytano kursu z kuponu Superbet tuż przed kliknięciem")
    if not odds_ok(displayed, ORDER.get("odds")):
        return out("skipped", "odds_drift", "kurs %s → %s tuż przed kliknięciem" % (ORDER.get("odds"), displayed))
    res = sb_place()
    if res.get("state") == "placed":
        if res.get("actualOdds") is None:
            res["actualOdds"] = displayed
        res["actualStake"] = float(ORDER.get("stake"))
        print("LV_PLACE_RESULT " + json.dumps(res, ensure_ascii=False))
    return res

# ---------------- main ----------------
try:
    ensure_real_tab()
except Exception:
    pass
# Karta w tle nie renderuje animowanych modali i kuponu (jak w lv-login.py, 10.10).
try:
    cdp("Page.bringToFront")
    time.sleep(0.5)
except Exception:
    pass
if ORDER.get("legs") and SLUG == "sts":
    sts_commit_ako() if PHASE == "commit" else sts_prepare_ako()
elif ORDER.get("legs"):
    out("needs_model", "ako_unsupported", "kupon wielonogowy poza skryptem")
elif SLUG == "sts":
    sts_commit() if PHASE == "commit" else sts_prepare()
elif SLUG == "superbet":
    sb_commit() if PHASE == "commit" else sb_prepare()
else:
    out("needs_model", "no_adapter", "bukmacher %s poza skryptem" % SLUG)
'''


def run_harness(order: dict, phase: str, cdp: str) -> tuple[list[dict], str]:
    cli = find_browser_use()
    if not cli:
        return [], "brak CLI browser-use (zainstaluj: uv tool install browser-use)"
    env = {
        k: v
        for k, v in OS_ENV.items()
        if k not in ("PYTHONPATH", "PYTHONHOME") and not SECRET_SHAPED.search(k)
    }
    env["BU_CDP_URL"] = cdp
    env.setdefault("ANONYMIZED_TELEMETRY", "false")
    env["LV_PLACE_ORDER"] = json.dumps(order, ensure_ascii=False)
    env["LV_PLACE_PHASE"] = phase
    env["LV_PLACE_SHOT"] = str(HERMES_HOME / f"lv-place-{order.get('betId', 'x')}.png")
    env["LV_SKILL_DIR"] = str(Path(__file__).resolve().parent)
    env.setdefault("LV_AGENT_CONFIG_FILE", str(HERMES_HOME / "lv-agent-config.json"))
    legs = order.get("legs")
    timeout = EXEC_TIMEOUT_S + (AKO_LEG_TIMEOUT_S * len(legs) if isinstance(legs, list) else 0)
    try:
        proc = subprocess.run(
            cli,
            input=HARNESS_PROGRAM,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            env=env,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return [], f"browser-use nie odpowiedział w {timeout} s"
    except OSError as exc:
        return [], f"nie udało się uruchomić browser-use: {exc}"
    results: list[dict] = []
    for line in (proc.stdout or "").splitlines():
        if line.startswith("LV_PLACE_RESULT "):
            try:
                results.append(json.loads(line[len("LV_PLACE_RESULT "):]))
            except json.JSONDecodeError:
                continue
    if results:
        return results, ""
    tail = "\n".join(((proc.stderr or "") + "\n" + (proc.stdout or "")).strip().splitlines()[-4:])
    return [], f"harness nie zwrócił wyniku (kod {proc.returncode}): {tail[:300]}"


def main(argv: list[str]) -> int:
    args = [a for a in argv if not a.startswith("--")]
    flags = [a for a in argv if a.startswith("--")]
    if len(args) != 1 or args[0] not in ("prepare", "commit"):
        sys.stderr.write("użycie: lv-place.py <prepare|commit> [--dry-run] [--cdp=URL] < zlecenie.json\n")
        return 2
    phase = args[0]
    cdp = OS_ENV.get("BU_CDP_URL") or DEFAULT_CDP
    for flag in flags:
        if flag.startswith("--cdp="):
            cdp = flag.split("=", 1)[1]
    try:
        order = json.load(sys.stdin)
    except ValueError as exc:
        return emit({"state": "failed", "reason": "bad_order", "detail": f"zlecenie nie jest JSON-em: {exc}"}, 2)
    if not isinstance(order, dict) or not order.get("betId"):
        return emit({"state": "failed", "reason": "bad_order", "detail": "brak betId"}, 2)
    if str(order.get("bookmaker")) not in BOOKMAKERS:
        return emit({"betId": order.get("betId"), "state": "needs_model", "reason": "no_adapter",
                     "detail": f"bukmacher {order.get('bookmaker')} poza skryptem"}, 1)
    results, error = run_harness(order, phase, cdp)
    if not results:
        return emit({"betId": order.get("betId"), "bookmaker": order.get("bookmaker"), "state": "needs_model",
                     "reason": "browser_error", "detail": error}, 1)
    # Ostatnia linia jest ostateczna (commit dopisuje actualOdds po „placed”).
    final = results[-1]
    final.setdefault("betId", order.get("betId"))
    ok = final.get("state") in ("ready", "placed", "skipped")
    return emit(final, 0 if ok else 1)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
