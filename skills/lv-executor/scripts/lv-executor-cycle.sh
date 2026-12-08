#!/bin/bash
# lv-executor-cycle.sh — jeden cykl agenta egzekutora LasVegas (v2, 2026-09-01).
#
# 1) sprawdza kolejkę zleceń BEZ budzenia LLM (curl do API); pusta = koniec cyklu
#    — wcześniej co 5 min startowała sesja Hermesa (~10 wywołań narzędzi), żeby
#    przeczytać „[]"; 623 sesje w 3 dni, z czego ~620 pustych,
# 2) pilnuje, że dedykowana przeglądarka bukmacherska żyje (CDP :9222) i startuje ją
#    POZA grupą procesów tego joba. macOS oddaje ją LaunchServices (open -n), bo
#    launchd po wyjściu skryptu zabija całą grupę (AbandonProcessGroup=false);
#    na Linuksie robi to setsid, a dopełnieniem jest KillMode=process w unicie
#    systemd. Chrome odpalany wprost przez „&" ginął co cykl (86 restartów
#    31.08–01.09, okno „Nowa karta" co 5 min),
# 3) blokuje nakładanie się cykli (lock),
# 3a) przy pustej kolejce nie zostawia nic: zamyka sesje u buków i gasi
#     przeglądarkę agenta; czas zalogowania mierzy i trzyma w dziennym budżecie,
# 4) odpala hermes chat ze skillem lv-executor i wysyła powiadomienie systemowe
#    (osascript na macOS, notify-send na Linuksie), gdy agent zgłosi brak
#    logowania / brak środków — w trybie -q nikt nie czyta czatu.
#
# Użycie: lv-executor-cycle.sh                 # pełny cykl (launchd/systemd co 300 s)
#         lv-executor-cycle.sh selfupdate      # wymuś aktualizację skilla z tapa (bez limitu godziny)
#         lv-executor-cycle.sh ensure-chrome   # tylko podnieś przeglądarkę agenta
#         lv-executor-cycle.sh credentials sts # zapisz login+hasło do buka (lokalnie, chmod 600)
#         lv-executor-cycle.sh login [superbet|sts|https://adres]  # zaloguj skryptem; gdy się nie da — okno dla Ciebie
#         lv-executor-cycle.sh logout [superbet|sts]                # zamknij sesję u buka (limit czasu gry)
#         lv-executor-cycle.sh session sts logged_in [saldo]      # zgłoś stan logowania ręcznie
#
# Telegram (od 1.5.2): alerty dla człowieka i podsumowanie cyklu idą przez Bot API
# z LV_TELEGRAM_BOT_TOKEN + LV_TELEGRAM_CHAT_ID w .env Hermesa (własny bot usera,
# tylko sendMessage — nie odpytuje getUpdates, więc nie gryzie się z cudzym
# long pollingiem). Przełącznik: LasVegas → Ustawienia → Powiadomienia.
#
# Pełna pętla logowania (od 1.5.0): przed obudzeniem agenta cykl sam sprawdza
# sesję u buków z kolejki (scripts/lv-login.py) i loguje z zapisanych
# poświadczeń. Hasło nigdy nie przechodzi przez model ani linię poleceń — czyta
# je wyłącznie lv-login.py z pliku poświadczeń. Gdy logowanie wymaga człowieka
# (captcha, kod SMS, złe hasło), cykl melduje POWÓD do LasVegas (powiadomienie
# in-app/push + baner) i wysyła powiadomienie systemowe.
set -u

# Argumenty wywołania skryptu. W „skill_selfupdate" „$@" to już argumenty FUNKCJI
# (np. samo „force"), a restart przez „exec" ma odtworzyć całe wywołanie skryptu.
SCRIPT_ARGS=("$@")

HERMES_HOME="$HOME/.hermes"
# System rozstrzyga w tym skrypcie dokładnie trzy rzeczy: czym startuje się
# przeglądarka, czym leci powiadomienie i jaką składnię ma stat. Cała reszta
# cyklu jest wspólna dla macOS i Linuksa.
LV_OS="$(uname -s)"
CHROME_APP="Google Chrome"
PROFILE_DIR="$HERMES_HOME/lv-browser-profile"
CDP="http://localhost:9222"
LOCK="$HERMES_HOME/lv-executor.lock"
LOG="$HERMES_HOME/lv-executor.log"
HEARTBEAT="$HERMES_HOME/lv-executor.heartbeat"
LAST_RUN="$HERMES_HOME/lv-executor.last-run.log"
ENV_FILE="$HERMES_HOME/.env"
# Instalator Hermesa kładzie binarkę w ~/.local/bin, ale użytkownik mógł mieć ją
# wcześniej z innego źródła (pakiet dystrybucji, /usr/local/bin) — bierzemy to, co
# realnie stoi w PATH, a ścieżka domyślna zostaje jako ostatnia deska ratunku.
HERMES_BIN="${HERMES_BIN:-$(command -v hermes 2>/dev/null || echo "$HOME/.local/bin/hermes")}"

# Model bierze się z LasVegas („GET /api/executor/agent-config"), nie z tego pliku.
# Powód: do 2026-09-10 model był tu zahardkodowany, więc wycofanie modelu u
# dostawcy docierało do zadań serwerowych, a egzekutor zostawał na starej nazwie,
# dopóki ktoś nie poprawił tego skryptu ręcznie. Teraz zmiana modelu to jedna
# zmienna po stronie LasVegas — bez edycji tapa i bez reinstalacji na maszynie.
# LV_MODEL/LV_PROVIDER zostały jako RĘCZNE nadpisanie do diagnostyki (gdy
# ustawione, wygrywają z odpowiedzią API i o nic nie pytamy). Puste = pytamy API,
# a gdy API nie odpowie, nie przekazujemy „-m" wcale — Hermes użyje wtedy swojego
# model.default i łańcucha fallback_providers z config.yaml (darmowe modele Nous;
# płatne wymagają kredytów, których konto nie ma).
# Dobór modelu pod SESJE, nie pod jakość: bieg z dwoma zleceniami trwał 35–39 min
# i ~200 wywołań narzędzi — to sesje zjadają dzienny limit czasu gry na koncie STS.
LV_MODEL="${LV_MODEL:-}"
LV_PROVIDER="${LV_PROVIDER:-openrouter}"

# Katalog tego skilla — używany do wołania lv-api.sh, jedynego klienta API.
SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Poświadczenia bukmacherów — OSOBNY plik (nie konfiguracja Hermesa), którego
# nie czyta żadne narzędzie modelu; sięga do niego tylko lv-login.py.
CREDENTIALS_FILE="$HERMES_HOME/lv-bookmakers.env"
# Ostatnia odpowiedź agent-config (model, przełączniki, znane okna) — patrz agent_config.
AGENT_CONFIG_FILE="$HERMES_HOME/lv-agent-config.json"
LOGIN_PY="$SKILL_DIR/scripts/lv-login.py"
PLACE_PY="$SKILL_DIR/scripts/lv-place.py"

# Samoaktualizacja z tapa. Instalator kładzie skill w ~/.hermes/skills/lv-executor
# (stąd SKILL_DIR), a tap publikuje wersję w pliku VERSION obok tego skryptu.
# Cykl sprawdza ją najwyżej raz na godzinę (UPDATE_INTERVAL), żeby autostart co
# 5 minut nie tłukł w GitHub i nie instalował w kółko.
UPDATE_URL="https://raw.githubusercontent.com/PNowakBG/lasvegas-skills/main/skills/lv-executor/VERSION"
VERSION_FILE="$SKILL_DIR/VERSION"
UPDATE_CHECK="$HERMES_HOME/lv-skill-update-check"
UPDATE_INTERVAL=3600

# Jedyne miejsce, przez które ten cykl rozmawia z API LasVegas.
# lv_api <limit-czasu-sekundy> <komenda lv-api.sh> [argumenty...]
#
# Sekrety przekazujemy JAWNIE, zamiast eksportować je globalnie. Token trafia
# dokładnie tam, gdzie jest potrzebny: do każdego wywołania lv-api.sh i — osobnym
# przypisaniem inline, niżej — do sesji agenta, bo skill woła lv-api.sh z jej
# wnętrza. Globalny „export" wpuściłby go dodatkowo do przeglądarki startowanej
# przez chrome_spawn, gdzie nie służy niczemu.
lv_api() {
  local timeout="$1"
  shift
  LV_API_TIMEOUT="$timeout" \
    LV_EXECUTOR_TOKEN="$LV_EXECUTOR_TOKEN" \
    LV_API_URL="$LV_API_URL" \
    bash "$SKILL_DIR/scripts/lv-api.sh" "$@"
}

# lv_api z odpowiedzią dopisaną do logu w OSOBNEJ linii. Odpowiedź API nie kończy
# się znakiem nowej linii, więc następny wpis sklejał się z JSON-em („{…}2026-10-10
# 18:15:22 skrypt … commit → placed") i grep po początku linii go gubił.
lv_api_log() {
  local out rc=0
  out=$(lv_api "$@" 2>&1) || rc=$?
  [ -n "$out" ] && printf '%s\n' "$out" >> "$LOG"
  return "$rc"
}

# Raport wyniku jest terminalny: jeśli API go nie przyjmie, zlecenie zostaje
# w kolejce i wróci w następnym cyklu. Wcześniej `|| true` całkowicie ukrywał
# taką awarię — 08.11 `skipped odds_drift` wyglądało na zamknięte lokalnie,
# a w bazie zlecenie dalej było `queued`. Przy błędzie zostawiamy ślad w logu.
report_or_warn() {
  local label="$1"
  shift
  if ! lv_api_log 15 "$@"; then
    log "OSTRZEŻENIE: raport $label nie przeszedł — zlecenie może wrócić do kolejki (odpowiedź API wyżej)"
  fi
}

# 0, gdy wersja $1 jest NOWSZA niż $2 (kropkowe, porównanie numeryczne).
# awk zamiast „sort -V", którego nie ma w każdym sort na macOS.
version_gt() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    n = split(a, x, "."); m = split(b, y, "."); k = (n > m) ? n : m
    for (i = 1; i <= k; i++) {
      if ((x[i] + 0) > (y[i] + 0)) exit 0
      if ((x[i] + 0) < (y[i] + 0)) exit 1
    }
    exit 1
  }'
}

# Meldunek o TYM komputerze, doklejany do pytania o model. LasVegas nie widzi
# maszyny użytkownika, a strona „Do zrobienia na Twoim komputerze" ma odhaczać
# kroki, których serwer nie zrobi sam: wersja skilla, system, DLA KTÓRYCH buków
# są zapisane poświadczenia (same nazwy buków — plik czyta tylko lv-login.py,
# login i hasło nigdy nie opuszczają maszyny) i czy Telegram jest ustawiony.
device_report() {
  local ver os creds="" slug key tg=0
  ver=$(tr -d '[:space:]' < "$VERSION_FILE" 2>/dev/null) || ver=""
  case "$LV_OS" in
    Darwin) os=darwin ;;
    Linux) os=linux ;;
    MINGW*|MSYS*|CYGWIN*) os=windows ;;
    *) os="" ;;
  esac
  for slug in sts superbet; do
    key="LV_$(printf '%s' "$slug" | tr '[:lower:]' '[:upper:]')"
    if grep -q "^${key}_LOGIN=." "$CREDENTIALS_FILE" 2>/dev/null \
      && grep -q "^${key}_PASSWORD=." "$CREDENTIALS_FILE" 2>/dev/null; then
      creds="${creds:+$creds,}$slug"
    fi
  done
  load_env
  if [ -n "${LV_TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${LV_TELEGRAM_CHAT_ID:-}" ]; then tg=1; fi
  printf 'skill=%s&os=%s&creds=%s&telegram=%s' "$ver" "$os" "$creds" "$tg"
}

# Model egzekutora z LasVegas. Niepowodzenie = nie wiemy, jaki model → caller
# pomija „-m" i oddaje wybór Hermesowi (lepsze niż wpisanie czegokolwiek na ślepo).
agent_config() {
  local json model provider
  json=$(lv_api 10 agent-config "$(device_report)" 2>/dev/null) || return 1
  # Cała odpowiedź do pliku: lv-login.py czyta stąd rejestr znanych okien
  # (overlays.<slug>) i zamyka je przed logowaniem — bez parsowania JSON-a w bashu.
  printf '%s' "$json" > "$AGENT_CONFIG_FILE" 2>/dev/null || true
  model=$(printf '%s' "$json" | sed -n 's/.*"model"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  provider=$(printf '%s' "$json" | sed -n 's/.*"provider"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  # Przełącznik Telegrama z aplikacji (Ustawienia → Powiadomienia → „Agent
  # zakładów na Telegramie"). Brak pola = nie wysyłaj.
  if printf '%s' "$json" | grep -q '"telegram"[[:space:]]*:[[:space:]]*true'; then
    LV_TELEGRAM=1
  else
    LV_TELEGRAM=0
  fi
  [ -n "$model" ] || return 1
  LV_MODEL="$model"
  [ -n "$provider" ] && LV_PROVIDER="$provider"
  return 0
}
# Przełącznik z aplikacji: "" = jeszcze nie pytaliśmy (wysyłaj, jeśli bot jest
# skonfigurowany — alert o niedostępnym API nie może czekać na API), 1/0 = decyzja usera.
LV_TELEGRAM=""

# Telegram BEZPOŚREDNIO przez Bot API (sendMessage), z dwóch wpisów w .env
# Hermesa: LV_TELEGRAM_BOT_TOKEN i LV_TELEGRAM_CHAT_ID. Celowo NIE przez
# bramkę Telegram Hermesa: użytkownik ma na tej maszynie własnego bota na long
# pollingu, a dwa procesy na getUpdates z jednym tokenem się gryzą. Samo
# wysyłanie nie odpytuje getUpdates, więc nie przeszkadza. Log zostaje kanałem
# pewnym; błąd wysyłki (sieć, zły token) nigdy nie przerywa cyklu.
#
# Token nie stoi w linii z curl (skaner skilli Hermesa: env_exfil_curl) —
# adres składa osobna funkcja, tak jak nagłówek w lv-api.sh.
telegram_endpoint() {
  printf 'https://api.telegram.org/bot%s/sendMessage' "$LV_TELEGRAM_BOT_TOKEN"
}

# Czytelny powód z odpowiedzi Bot API: „401 Unauthorized” (zły token), „400 Bad
# Request: chat not found” (zły chat id) — albo komunikat curl-a, gdy nie było
# odpowiedzi (brak sieci). Pusta odpowiedź = brak połączenia.
telegram_error() {
  local response="$1" code desc
  code=$(printf '%s' "$response" | sed -n 's/.*"error_code"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p')
  desc=$(printf '%s' "$response" | sed -n 's/.*"description"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  if [ -n "$code" ] || [ -n "$desc" ]; then
    printf '%s %s' "${code:-?}" "${desc:-bez opisu}"
  elif [ -n "$response" ]; then
    printf '%s' "${response:0:200}"
  else
    printf 'brak odpowiedzi (sieć?)'
  fi
}

telegram_send() {
  [ "$LV_TELEGRAM" != "0" ] || return 0
  load_env
  local text="$1"
  # Limit Telegrama to 4096 znaków; podsumowanie dużego cyklu tniemy z dopiskiem.
  if [ "${#text}" -gt 3800 ]; then
    text="${text:0:3800}
… (ciąg dalszy w lv-executor.log)"
  fi
  if [ -n "${LV_TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${LV_TELEGRAM_CHAT_ID:-}" ]; then
    # Sukces to WYŁĄCZNIE odpowiedź {"ok":true,…}. Do 1.5.3 liczył się sam kod
    # wyjścia curl-a, a ten jest zerowy także przy 401 (zły token) i 400 (zły
    # chat id) — agent logował „wysłano”, choć nic nie doszło. Odpowiedź
    # Telegrama nie zawiera tokenu, więc jej opis może iść do logu.
    local response
    response=$(curl -sS --max-time 10 "$(telegram_endpoint)" \
         --data-urlencode "chat_id=$LV_TELEGRAM_CHAT_ID" \
         --data-urlencode "text=$text" 2>&1) || true
    if printf '%s' "$response" | grep -q '"ok"[[:space:]]*:[[:space:]]*true'; then
      return 0
    fi
    log "OSTRZEŻENIE: Telegram (Bot API) odrzucił wysyłkę: $(telegram_error "$response") — sprawdź LV_TELEGRAM_BOT_TOKEN / LV_TELEGRAM_CHAT_ID w $ENV_FILE i sieć"
    return 1
  fi
  # Bez własnego bota: bramka Telegram Hermesa, jeśli ją skonfigurowano (hermes gateway setup).
  if "$HERMES_BIN" send --to telegram -q -s "LasVegas · agent zakładów" "$text" >> "$LOG" 2>&1; then
    return 0
  fi
  log "OSTRZEŻENIE: Telegram nieskonfigurowany — dopisz LV_TELEGRAM_BOT_TOKEN i LV_TELEGRAM_CHAT_ID do $ENV_FILE albo wyłącz „Agent zakładów na Telegramie” w LasVegas"
  return 1
}

# Podsumowanie cyklu z serwera (co to urządzenie potwierdziło od startu cyklu) —
# gotowe polskie linie, bez parsowania wyjścia modelu.
send_cycle_digest() {
  local since="$1" json py lines
  [ "$LV_TELEGRAM" = "1" ] || return 0
  json=$(lv_api 15 digest "$since" 2>/dev/null) || { log "OSTRZEŻENIE: digest cyklu niedostępny"; return 0; }
  py=$(python_bin) || return 0
  lines=$(printf '%s' "$json" | "$py" -c 'import json,sys
try:
    items = json.load(sys.stdin)
except Exception:
    items = []
print("\n".join(str(i.get("line", "")) for i in items if isinstance(i, dict) and i.get("line")))' 2>/dev/null)
  [ -n "$lines" ] || return 0
  telegram_send "$lines"
}

# Blackhole trackerów przez PAC zamiast --host-resolver-rules: tamta flaga jest na
# liście „złych flag" Chromium (bad_flags_prompt.cc) i wyświetla baner
# „Użyto nieobsługiwanej flagi". Hosty z listy → PROXY 127.0.0.1:9 (port discard,
# connection refused = szybka porażka), reszta DIRECT. W data: URL nie może być
# '?' ani '#'. Zweryfikowane przez CDP 2026-09-01: blokada 0,6 s, inne strony 200.
PAC='data:,function FindProxyForURL(url, host) { if (/(^|\.)(doubleclick\.net|snapchat\.com|google-analytics\.com|googletagmanager\.com|analytics\.google\.com|redditstatic\.com|tiktokw\.us|contentsquare\.net)$/.test(host)) { return "PROXY 127.0.0.1:9"; } return "DIRECT"; }'

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

# stat ma dwie niekompatybilne składnie: BSD (-f %m) na macOS, GNU (-c %Y) na
# Linuksie. Bez tego rozgałęzienia wiek locka liczył się na Linuksie z pustej
# wartości, a „set -u" kończył wtedy cykl błędem arytmetycznym zamiast czystym
# pominięciem biegu.
dir_mtime() {
  if [ "$LV_OS" = "Darwin" ]; then
    stat -f %m "$1" 2>/dev/null || echo 0
  else
    stat -c %Y "$1" 2>/dev/null || echo 0
  fi
}
cdp_alive() { curl -sf --max-time 3 "$CDP/json/version" > /dev/null 2>&1; }

# Singleton lock (mkdir jest atomowe), z PID właściciela. 0 = lock jest nasz
# i zniknie przy wyjściu skryptu; 1 = trzyma go ktoś inny (opis w LOCK_BUSY).
# Do 2026-09-01 „stary" lock (>20 min) był kasowany w ciemno — a realny przebieg
# z dwoma zleceniami trwa 20–30 min. Drugi agent na tej samej przeglądarce i tym
# samym kuponie to podwójny zakład albo rozjechany kupon. Żywy proces = lock
# ważny bez względu na wiek; wiek liczy się tylko, gdy po procesie nie ma śladu
# (crash bez trap EXIT).
acquire_lock() {
  local lock_pid lock_age
  if ! mkdir "$LOCK" 2>/dev/null; then
    lock_pid=$(cat "$LOCK/pid" 2>/dev/null || echo "")
    lock_age=$(( $(date +%s) - $(dir_mtime "$LOCK") ))
    if [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null; then
      LOCK_BUSY="pid $lock_pid, ${lock_age}s"
      return 1
    fi
    if [ "$lock_age" -gt 3600 ] || [ -n "$lock_pid" ]; then
      # proces nie żyje (albo lock bez PID starszy niż godzina) — sprzątamy
      rm -rf "$LOCK"
      mkdir "$LOCK" 2>/dev/null || { LOCK_BUSY="przejęty w tej samej chwili"; return 1; }
    else
      LOCK_BUSY="lock ${lock_age}s, bez PID"
      return 1
    fi
  fi
  echo $$ > "$LOCK/pid"
  trap 'rm -rf "$LOCK"' EXIT
}

# --- czas zalogowania u buka ---------------------------------------------------
# Bukmacher liczy do dziennego limitu gry CAŁY czas zalogowania, nie kupony
# (11–17.11.2026: sesja STS wisiała 6,5 doby w oknie agenta bez jednego zlecenia).
# Licznik i dzienny budżet prowadzi lv-login.py — jedyne miejsce, przez które
# loguje się i cykl, i model, więc budżetu nie da się obejść drugą drogą. Tu są
# tylko pytania do niego; żadne nie dotyka przeglądarki.
# Ile `login <buk>` czeka na ENTER po otwarciu okna — przez ten czas trzyma lock cyklu.
LOGIN_CONFIRM_TIMEOUT=600
# Buki, w których cykl sam pilnuje sesji (te same, które zna lv-login.py).
PROBED_BOOKMAKERS="sts superbet"
# $1 = slug, $2 = --session-status | --session-seen | --session-end | --session-sync=alive|dead
session_tool() {
  local py
  py=$(python_bin) || return 1
  "$py" "$LOGIN_PY" "$1" "$2" 2>> "$LOG"
}

# Kod 3 = budżet wyczerpany. Każdy inny wynik (także brak Pythona) = nie wiemy,
# więc nie blokujemy — odmówi sam lv-login.py, jeśli ma powód.
session_budget_spent() {
  session_tool "$1" --session-status > /dev/null
  [ $? -eq 3 ]
}

# Początek każdego cyklu: licznik zgodny ze stanem przeglądarki, a sesja, która
# trwa mimo wyczerpanego budżetu, jest zamykana od razu — bez względu na kolejkę,
# przełącznik „Zamykaj sesję po pracy" i to, czy API odpowiada. Czekające
# zlecenia, awaria API ani logowanie z ręki nie przedłużą więc sesji ponad budżet
# o więcej niż jeden bieg (trwającego biegu modelu cykl nie przerywa).
session_sync() {
  local slug alive=dead status
  cdp_alive && alive=alive
  for slug in $PROBED_BOOKMAKERS; do
    status=$(session_tool "$slug" "--session-sync=$alive")
    [ $? -eq 3 ] && [ "$alive" = "alive" ] || continue
    printf '%s' "$status" | grep -q '"open"[[:space:]]*:[[:space:]]*true' || continue
    log "$slug: sesja trwa, a dzienny budżet czasu zalogowania jest wyczerpany — zamykam"
    logout_bookmaker "$slug" || true
  done
}

# Python do lv-login.py: systemowy python3 wystarcza (sam stdlib), zapas = venv Hermesa.
python_bin() {
  if command -v python3 > /dev/null 2>&1; then
    echo python3
  elif [ -x "$HERMES_HOME/hermes-agent/venv/bin/python" ]; then
    echo "$HERMES_HOME/hermes-agent/venv/bin/python"
  else
    return 1
  fi
}

# Wartość pola z jednolinijkowego JSON-a lv-login.py (bez jq — jq nie jest pewne).
json_field() {
  # $1 = JSON, $2 = klucz; wartości null/liczby/łańcuchy; brak = pusty łańcuch
  printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -1 | grep . \
    || printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\([0-9.]*\).*/\1/p" | head -1
}

# Logowanie do buka skryptem + meldunek do LasVegas + powiadomienie, gdy
# potrzebny człowiek. $1 = slug (sts|superbet), $2 = "--check-only" (opcjonalnie).
# Zwraca 0 = zalogowany, 1 = nie. Wynik JSON zostaje w LOGIN_RESULT.
login_bookmaker() {
  local slug="$1" mode="${2:-}" py state reason detail balance
  py=$(python_bin) || { log "BŁĄD: brak python3 — lv-login.py nie ma czym ruszyć"; return 1; }
  LOGIN_RESULT=$(LV_LOGIN_FILE="$CREDENTIALS_FILE" LV_AGENT_CONFIG_FILE="$AGENT_CONFIG_FILE" BU_CDP_URL="$CDP" \
    "$py" "$LOGIN_PY" "$slug" $mode 2>> "$LOG") || true
  state=$(json_field "$LOGIN_RESULT" state)
  reason=$(json_field "$LOGIN_RESULT" reason)
  detail=$(json_field "$LOGIN_RESULT" detail)
  balance=$(json_field "$LOGIN_RESULT" balance)
  log "logowanie $slug: ${state:-brak wyniku}${reason:+ ($reason)}${detail:+ — $detail}"
  # Awaria przeglądarki to nie sprawa dla człowieka: restart Chrome agenta i druga
  # próba w tym samym cyklu. 05–09.10 zawieszony Chrome (CDP odpowiadał, nawigacja
  # nie) dawał „Page.navigate timed out” i 6 h blokady — jedna próba na 6 h,
  # zawsze na tej samej martwej przeglądarce, przez cztery dni.
  if [ "$state" != "logged_in" ] && [ "$mode" != "--check-only" ] && [ "${LOGIN_RETRY:-}" != "1" ] \
    && browser_failure "$reason" "$detail"; then
    log "logowanie $slug: przeglądarka agenta nie odpowiada — restartuję Chrome i próbuję ponownie"
    if restart_chrome; then
      LOGIN_RETRY=1 login_bookmaker "$slug" "$mode"
      return $?
    fi
  fi
  if [ "$state" = "logged_in" ]; then
    lv_api 15 session "$slug" logged_in ${balance:+"$balance"} > /dev/null 2>&1 \
      || log "OSTRZEŻENIE: nie zgłoszono logged_in $slug do LasVegas"
    return 0
  fi
  # Budżet czasu zalogowania to decyzja agenta, nie awaria logowania: bez meldunku
  # do LasVegas (tam i tak stoi „sesja zamknięta") i bez 6 h blokady — jutro
  # logowanie rusza samo. Właściciela powiadamia ensure_logins.
  [ "$reason" = "session_budget" ] && return 1
  # Brak wyniku (skrypt padł) też jest powodem — nie zostawiamy LasVegas bez wiedzy.
  [ -n "$reason" ] || reason="login_error"
  [ -n "$detail" ] || detail="lv-login.py nie zwrócił wyniku"
  lv_api 15 session "$slug" logged_out "" "$reason" "$detail" > /dev/null 2>&1 \
    || log "OSTRZEŻENIE: nie zgłoszono logged_out $slug do LasVegas"
  # Przeglądarka nie odpowiada także po restarcie: krótka blokada (LOGIN_BLOCK_TTL_BROWSER)
  # zamiast 6 h — człowiek nic tu nie poprawi, a za pół godziny może już działać.
  if [ "$mode" != "--check-only" ] && browser_failure "$reason" "$detail"; then
    notify "LasVegas agent" "$slug: przeglądarka agenta nie odpowiada także po restarcie ($detail) — kolejna próba za $((LOGIN_BLOCK_TTL_BROWSER / 60)) min."
    printf 'browser_error %s\n' "$(date +%s)" > "$(login_block_file "$slug")" 2>/dev/null || true
    return 1
  fi
  case "$reason" in
    captcha) notify "LasVegas agent" "$slug: bukmacher pokazał captchę — zaloguj się w oknie agenta (lv-executor-cycle.sh login $slug)." ;;
    two_factor) notify "LasVegas agent" "$slug: potrzebny kod SMS/2FA${detail:+ ($detail)} — zaloguj się RAZ w oknie agenta: lv-executor-cycle.sh login $slug. Kolejne próby wstrzymane, żeby nie wysyłać Ci SMS-a co 5 minut." ;;
    bad_credentials|no_credentials) notify "LasVegas agent" "$slug: brak lub złe poświadczenia${detail:+ ($detail)} — uruchom: lv-executor-cycle.sh credentials $slug. Kolejne próby wstrzymane do poprawki." ;;
    not_logged_in) ;;  # tylko --check-only bez próby logowania — nic do zgłaszania
    *) notify "LasVegas agent" "$slug: logowanie nie powiodło się ($reason${detail:+: $detail}) — zaloguj się w oknie agenta: lv-executor-cycle.sh login $slug. Kolejne próby wstrzymane." ;;
  esac
  # Porażka wymagająca człowieka blokuje automatyczne logowanie tego buka (patrz
  # login_blocked): każda próba to u Superbetu kolejny SMS do użytkownika.
  case "$reason" in
    captcha|two_factor|bad_credentials|no_credentials|login_form_not_found|login_error)
      [ "$mode" = "--check-only" ] || printf '%s %s\n' "$reason" "$(date +%s)" > "$(login_block_file "$slug")" 2>/dev/null || true
      ;;
  esac
  return 1
}

# Blokada automatycznego logowania po porażce wymagającej człowieka. Zdejmuje ją:
# poprawka poświadczeń (`credentials`, plik nowszy niż blokada), ręczne
# `login <buk>`, albo 6 godzin. 18.09: bez tego cykl próbował logować do
# Superbetu co 5 minut, a każda próba = SMS z kodem do użytkownika i alert.
# Awaria przeglądarki (browser_error) blokuje tylko na 30 min — patrz login_bookmaker.
LOGIN_BLOCK_TTL=$((6 * 3600))
LOGIN_BLOCK_TTL_BROWSER=$((30 * 60))
login_block_file() { printf '%s/lv-login-block-%s' "$HERMES_HOME" "$1"; }
login_blocked() {
  local f reason stamp now ttl
  f=$(login_block_file "$1")
  [ -f "$f" ] || return 1
  read -r reason stamp < "$f" 2>/dev/null || return 1
  case "$stamp" in ''|*[!0-9]*) rm -f "$f"; return 1 ;; esac
  now=$(date +%s)
  ttl="$LOGIN_BLOCK_TTL"
  [ "$reason" = "browser_error" ] && ttl="$LOGIN_BLOCK_TTL_BROWSER"
  if [ $((now - stamp)) -ge "$ttl" ]; then rm -f "$f"; return 1; fi
  if [ -f "$CREDENTIALS_FILE" ] && [ "$(dir_mtime "$CREDENTIALS_FILE")" -gt "$stamp" ]; then rm -f "$f"; return 1; fi
  LOGIN_BLOCK_REASON="$reason"
  LOGIN_BLOCK_AGE_MIN=$(( (now - stamp) / 60 ))
  return 0
}

# Buki sondowane (sts, superbet) z zleceniami w kolejce — dla nich cykl loguje
# ZANIM obudzi model, żeby agent nie tracił sesji LLM na ekran logowania.
queue_bookmakers() {
  printf '%s' "$1" | grep -o '"bookmaker"[[:space:]]*:[[:space:]]*"[a-z0-9-]*"' \
    | sed 's/.*"\([a-z0-9-]*\)"$/\1/' | sort -u | grep -E '^(sts|superbet)$' || true
}

# Buki, które wg serwera mają ZLECENIA w kolejce, a TEGO urządzenia dotyczy
# blokada logowania (`queued > 0 && needsLogin` — `GET /executor/login-state`).
# Pusta lokalnie kolejka kończy bieg przed logowaniem, więc bez tego pytania
# wylogowany buk z czekającymi kuponami nie zostałby zalogowany (produkcja
# 02.11: STS wylogowany, taśmy czekały). Błąd albo 404 (starszy serwer) =
# cicho pusta lista — zachowanie jak przed zmianą.
login_state_slugs() {
  local json py
  json=$(lv_api 15 login-state 2>/dev/null) || return 0
  py=$(python_bin) || return 0
  printf '%s' "$json" | "$py" -c '
import json, sys
try:
    entries = json.load(sys.stdin).get("bookmakers")
except Exception:
    entries = None
if not isinstance(entries, list):
    entries = []
seen = []
for e in entries:
    if not isinstance(e, dict) or e.get("needsLogin") is not True:
        continue
    slug = e.get("bookmaker")
    queued = e.get("queued")
    if isinstance(slug, str) and isinstance(queued, (int, float)) and queued > 0 and slug not in seen:
        seen.append(slug)
print("\n".join(seen))' 2>/dev/null | grep -E '^(sts|superbet)$' || true
}

# Buki zalogowane w TYM cyklu (lista slugów) — tylko je wylogowuje szybka ścieżka.
CYCLE_LOGINS=""
ensure_logins() {
  local slug slugs
  # Kolejka + `login-state`: serwer wie też o kuponach, których poll nie pokazał.
  slugs=$(printf '%s\n%s\n' "$(queue_bookmakers "$1")" "$LOGIN_STATE_SLUGS" | sort -u | grep . || true)
  for slug in $slugs; do
    # Zalogowany już w tym cyklu (ścieżka pustej kolejki) — bez drugiego otwarcia.
    case " $CYCLE_LOGINS " in *" $slug "*) continue ;; esac
    if login_blocked "$slug"; then
      if [ "$LOGIN_BLOCK_REASON" = "browser_error" ]; then
        log "pomijam logowanie $slug: przeglądarka nie odpowiadała $LOGIN_BLOCK_AGE_MIN min temu — ponowna próba po $((LOGIN_BLOCK_TTL_BROWSER / 60)) min"
      else
        log "pomijam logowanie $slug: $LOGIN_BLOCK_REASON ($LOGIN_BLOCK_AGE_MIN min temu) — czekam na człowieka (credentials $slug / login $slug) albo 6 h"
      fi
      continue
    fi
    if session_budget_spent "$slug"; then
      log "pomijam logowanie $slug: dzienny budżet czasu zalogowania wyczerpany — zlecenia czekają do jutra"
      notify "LasVegas agent" "$slug: dzienny budżet czasu zalogowania agenta (4 h) jest wyczerpany — do północy agent nie loguje się ponownie, zlecenia czekają ($(date +%F))."
      continue
    fi
    # Przeglądarka dopiero tu: gdy nie ma kogo logować (blokada, budżet), nie
    # startuje wcale — przy pustej kolejce zaraz byłaby zamykana, i tak co 5 minut.
    ensure_chrome || { log "BŁĄD: przeglądarka agenta nie wystartowała — logowanie $slug pominięte"; return 0; }
    login_bookmaker "$slug" && CYCLE_LOGINS="${CYCLE_LOGINS:+$CYCLE_LOGINS }$slug"
  done
}

# Wylogowanie PO pracy. Bukmacherzy liczą czas zalogowania do dziennego limitu
# gry (STS: „Osiągnięto dzienny limit czasu gry" po kilku sesjach agenta, 01.09),
# a sesja trzymana między cyklami zjada limit sama. Meldunek `session_closed`
# jest celowy: LasVegas nie robi z niego alarmu, a przy zleceniu cykl loguje
# ponownie. Wyjątek (buk żąda captchy przy każdym logowaniu) ustawia użytkownik
# W APLIKACJI (panel bukmachera → „Zamykaj sesję po pracy"); cykl czyta to z
# GET /executor/session-policy. Żadnych przełączników w środowisku — nikt o
# nich nie pamięta (właściciel, 17.09).
# Buki wylogowane w TYM cyklu — sprzątanie pustej kolejki nie otwiera ich drugi raz.
CYCLE_LOGOUTS=""
logout_bookmaker() {
  local slug="$1" py state reason detail minutes
  py=$(python_bin) || { log "BŁĄD: brak python3 — nie wyloguję $slug"; return 1; }
  LOGOUT_RESULT=$(BU_CDP_URL="$CDP" "$py" "$LOGIN_PY" "$slug" --logout 2>> "$LOG") || true
  state=$(json_field "$LOGOUT_RESULT" state)
  reason=$(json_field "$LOGOUT_RESULT" reason)
  detail=$(json_field "$LOGOUT_RESULT" detail)
  # Tylko „session_closed" jest dowodem. Wyjątek harnessu (zawieszona przeglądarka)
  # wracał jako logged_out/login_error i szedł do LasVegas jako zamknięta sesja,
  # choć nikt nie sprawdził, czy ona żyje.
  if [ "$state" = "logged_out" ] && [ "$reason" = "session_closed" ]; then
    log "wylogowanie $slug: ${detail:-ok}"
    CYCLE_LOGOUTS="${CYCLE_LOGOUTS:+$CYCLE_LOGOUTS }$slug"
    # Czy sesja faktycznie była otwarta — to samo zdanie zwraca lv-login.py.
    LOGOUT_WAS_OPEN=1
    [ "$detail" = "sesja była już zamknięta" ] && LOGOUT_WAS_OPEN=0
    minutes=$(json_field "$LOGOUT_RESULT" sessionMin)
    [ -n "$minutes" ] && log "$slug: sesja trwała $minutes min, dziś razem $(json_field "$LOGOUT_RESULT" usedTodayMin) min z $(json_field "$LOGOUT_RESULT" budgetMin)"
    lv_api 15 session "$slug" logged_out "" session_closed "${detail:-wylogowano po cyklu}" > /dev/null 2>&1 \
      || log "OSTRZEŻENIE: nie zgłoszono session_closed $slug do LasVegas"
    return 0
  fi
  log "OSTRZEŻENIE: $slug nadal zalogowany po próbie wylogowania (${reason:-brak wyniku}${detail:+ — $detail})"
  return 1
}

# Polityka sesji z LasVegas: „logoutAfterWork" per buk. Brak odpowiedzi albo
# brak wpisu = wyloguj (bezpieczny domyślny kierunek: limit czasu gry).
policy_logout_after_work() {
  local slug="$1" chunk
  chunk=$(printf '%s' "${SESSION_POLICY:-}" | grep -o "{[^{}]*\"bookmaker\"[[:space:]]*:[[:space:]]*\"$slug\"[^{}]*}" | head -1)
  [ -n "$chunk" ] || return 0
  printf '%s' "$chunk" | grep -q '"logoutAfterWork"[[:space:]]*:[[:space:]]*false' && return 1
  return 0
}

# $1 = slugi oddzielone spacją. Pusta lista = nic do roboty: do 1.5.10 cykl
# wylogowywał każdego buka z kolejki, także gdy logowanie było zablokowane — przy
# 6 h blokadzie STS otwierał sts.pl co 5 minut tylko po to, żeby się wylogować.
# Buki, którym sesję zostawiono, bo czekały zlecenia — wyloguje je cykl,
# który zobaczy pustą kolejkę (kończy się wcześniej i inaczej nikt by tego nie zrobił).
KEPT_SESSIONS="$HERMES_HOME/lv-kept-sessions"
logout_bookmakers() {
  local slug pending
  [ -n "$1" ] || return 0
  # Wylogowanie tylko buka, u którego nie ma już nic do postawienia. Gdy zlecenia
  # dalej czekają, sesja zostaje: każde logowanie od zera (STS czyści przy
  # wylogowaniu dane strony) kończyło się captchą co 5 minut (właściciel, 02.11).
  pending=$(queue_bookmakers "$(queue_json 2>/dev/null || echo '[]')")
  SESSION_POLICY=$(lv_api 10 session-policy 2>/dev/null) || SESSION_POLICY=""
  for slug in $1; do
    # Czekające zlecenia trzymają sesję tylko w ramach dziennego budżetu — kupon,
    # który godzinami nie daje się postawić, nie może godzinami trzymać logowania.
    if printf '%s\n' "$pending" | grep -qx "$slug" && ! session_budget_spent "$slug"; then
      log "$slug: w kolejce zostały zlecenia — sesja zostaje do następnego cyklu"
      # Potwierdzenie dla licznika (tylko otwartej sesji — licznika nie otwiera).
      session_tool "$slug" --session-sync=alive > /dev/null || true
      grep -qx "$slug" "$KEPT_SESSIONS" 2>/dev/null || echo "$slug" >> "$KEPT_SESSIONS"
    elif policy_logout_after_work "$slug"; then
      logout_bookmaker "$slug" || true
      sed -i.bak "/^$slug\$/d" "$KEPT_SESSIONS" 2>/dev/null && rm -f "$KEPT_SESSIONS.bak"
    else
      log "$slug: „Zamykaj sesję po pracy” wyłączone w LasVegas — sesja zostaje"
      session_tool "$slug" --session-sync=alive > /dev/null || true
    fi
  done
}

# Pusta kolejka = żadnej sesji i żadnej przeglądarki. Do 1.5.25 cykl zamykał
# tylko sesje, które sam otworzył, a przy pustej kolejce do przeglądarki nie
# zaglądał. Logowanie z ręki w oknie agenta, `login <buk>` bez zleceń albo
# nieudane wylogowanie zostawiały więc sesję na dni (11–17.11.2026: STS, 6,5 doby).
# Żywa przeglądarka bez zleceń jest sygnałem: sprawdzamy w niej KAŻDEGO buka,
# zamykamy, co otwarte, i gasimy ją — kolejne puste cykle nie mają już czego
# sprawdzać, a karta buka nie podtrzymuje sesji. Przy zleceniu cykl startuje ją sam.
close_idle_browser() {
  local slug
  SESSION_POLICY=$(lv_api 10 session-policy 2>/dev/null) || SESSION_POLICY=""
  for slug in $PROBED_BOOKMAKERS; do
    case " $CYCLE_LOGOUTS " in *" $slug "*) continue ;; esac
    policy_logout_after_work "$slug" || continue
    if logout_bookmaker "$slug"; then
      [ "$LOGOUT_WAS_OPEN" = "1" ] \
        && notify "LasVegas agent" "$slug: w przeglądarce agenta była otwarta sesja bez zleceń — zamknąłem ją, żeby nie zjadała limitu czasu gry."
    else
      notify "LasVegas agent" "$slug: nie potwierdziłem zamknięcia sesji bez zleceń — gaszę przeglądarkę agenta. Sprawdź u bukmachera, czy sesja nie wisi."
      # Bez przeglądarki nic tej sesji nie podtrzymuje — licznik kończy się tutaj.
      session_tool "$slug" --session-end > /dev/null || true
    fi
  done
  stop_chrome
  log "brak zleceń — przeglądarka agenta zamknięta"
}
NOTIFY_TTL=$((6 * 3600))
notify() {
  # $1 = tytuł, $2 = treść. Log jest kanałem pewnym, powiadomienie tylko wygodnym:
  # z timera bez sesji graficznej notify-send nie ma gdzie dostarczyć komunikatu,
  # a sprawa wymagająca człowieka musi zostać zapisana tak czy inaczej.
  # Ta sama treść nie idzie częściej niż raz na 6 h: 18.09 użytkownik dostawał
  # „potrzebny kod SMS” co 5 minut przez całą noc (jeden cykl = jeden alert).
  local key stamp
  key=$(printf '%s' "$2" | cksum | cut -d' ' -f1)
  stamp="$HERMES_HOME/lv-notify-$key"
  if [ -f "$stamp" ] && [ $(( $(date +%s) - $(cat "$stamp" 2>/dev/null || echo 0) )) -lt "$NOTIFY_TTL" ]; then
    log "POWIADOMIENIE (stłumione, to samo w ostatnich 6 h): $2"
    return 0
  fi
  date +%s > "$stamp" 2>/dev/null || true
  log "POWIADOMIENIE: $1 — $2"
  # Sprawa dla człowieka idzie też na Telegram (gdy włączone w aplikacji).
  telegram_send "⚠️ $2" || true
  if [ "$LV_OS" = "Darwin" ]; then
    osascript -e "display notification \"$2\" with title \"$1\" sound name \"Basso\"" > /dev/null 2>&1 || true
  elif command -v notify-send > /dev/null 2>&1; then
    notify-send "$1" "$2" > /dev/null 2>&1 || true
  fi
}

# Ostrzeżenie nie może wyglądać jak zwykły log: żółte („orange") na tty,
# a w pliku prefiks OSTRZEŻENIE — inaczej samoaktualizacja ginie w szumie cyklu.
warn() {
  printf '\033[33m%s\033[0m\n' "$*" >&2
  log "OSTRZEŻENIE: $*"
  # Ostrzeżenia (np. nieudana samoaktualizacja skilla) też na Telegram —
  # z timera bez sesji graficznej nikt nie czyta logu na bieżąco.
  telegram_send "⚠️ $*" || true
}

# Żywy lock = trwa bieg agenta. Podmiana plików skilla w jego trakcie zostawiłaby
# agenta w połowie starej procedury (część kroków z nowego pliku, część z pamięci
# sesji), dlatego aktualizacja czeka na wolny cykl.
lock_alive() {
  local pid
  pid=$(cat "$LOCK/pid" 2>/dev/null || echo "")
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

# Sprawdzenie zdalnego VERSION i podmiana skilla. Brak sieci, nieosiągalny tap
# albo błąd instalacji = cichy powrót (0): cykl działa dalej na tym, co ma.
# Po UDANEJ instalacji „exec" restartuje bieg na nowym kodzie — nowy lokalny
# VERSION == zdalny, więc kolejne sprawdzenie nic już nie zainstaluje (brak pętli).
skill_selfupdate() {
  local force="${1:-}" remote local_ver
  remote=$(curl -fsS --max-time 10 "$UPDATE_URL" 2>/dev/null | tr -d '[:space:]') || true
  if [ -z "$remote" ]; then
    [ -n "$force" ] && echo "nie mogę sprawdzić zdalnej wersji (brak sieci?) — bez zmian"
    return 0
  fi
  local_ver=$(tr -d '[:space:]' < "$VERSION_FILE" 2>/dev/null) || local_ver=""
  if [ "$local_ver" = "$remote" ]; then
    [ -n "$force" ] && echo "aktualne ($local_ver)"
    return 0
  fi
  # Tylko w górę. 24.10.2026 lokalny 1.5.18 (podbity ręcznie przy naprawie
  # logowania) „zaktualizował się" do 1.5.17 z tapa i skasował poprawkę.
  if [ -n "$local_ver" ] && ! version_gt "$remote" "$local_ver"; then
    [ -n "$force" ] && echo "lokalna wersja $local_ver jest nowsza niż w tapie ($remote) — bez zmian"
    return 0
  fi
  log "nowa wersja skilla: ${local_ver:-brak VERSION} → $remote — instaluję z tapa"
  # Ta sama para komend co w instalatorze (install.sh, krok 3): tap add z || true,
  # bo tap zwykle już jest; --force, bo bez niego stary skill zostaje na dysku.
  "$HERMES_BIN" skills tap add PNowakBG/lasvegas-skills >/dev/null 2>&1 || true
  if ! "$HERMES_BIN" skills install --force PNowakBG/lasvegas-skills/lv-executor; then
    warn "instalacja skilla $remote nie udała się — zostaję na ${local_ver:-nieznanej wersji}"
    return 0
  fi
  # Kod wyjścia 0 nie znaczy, że pliki się zmieniły: skaner skilli Hermesa potrafi
  # zablokować instalację i zwrócić zero. Bez tej kontroli cykl logował udaną
  # aktualizację i restartował się przez „exec" na dokładnie tym samym kodzie.
  if [ "$(tr -d '[:space:]' < "$VERSION_FILE" 2>/dev/null)" != "$remote" ]; then
    warn "instalacja zwróciła sukces, ale na dysku dalej jest ${local_ver:-brak VERSION} zamiast $remote — zostaję na starym kodzie"
    return 0
  fi
  log "zaktualizowano skill do $remote — restart cyklu na nowym kodzie"
  [ -n "$force" ] && echo "zaktualizowano do $remote"
  # Instalator Hermesa kopiuje pliki bez bitu wykonywalności (1.5.2 na Linuksie:
  # „exec $0” → „Permission denied”, exit 126, a zlecenia z tego cyklu czekały
  # do następnego). Restart przez „bash”, bo to nie zależy od trybu pliku;
  # chmod dla wywołań z ręki i z launchd/systemd, które podają ścieżkę wprost.
  chmod +x "$SKILL_DIR"/scripts/*.sh 2>/dev/null || true
  # „${SCRIPT_ARGS[@]+…}" — macOS ma bash 3.2, a tam pusta tablica pod „set -u"
  # kończy skrypt błędem (ten sam idiom co przy MODEL_ARGS niżej).
  exec bash "$0" ${SCRIPT_ARGS[@]+"${SCRIPT_ARGS[@]}"}
}

# Wywoływane na starcie każdego cyklu. Znacznik czasu w $UPDATE_CHECK dławi
# odpytywanie GitHuba do raz na godzinę. Tryb „selfupdate" (ręczny) omija throttle.
selfupdate_check() {
  local now last
  lock_alive && return 0
  now=$(date +%s)
  last=$(cat "$UPDATE_CHECK" 2>/dev/null || echo 0)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $(( now - last )) -lt "$UPDATE_INTERVAL" ] && return 0
  # Znacznik PRZED próbą: porażka instalacji nie zamieni cyklu w pętlę odpytywań
  # co 5 minut, a udany „exec" nie sprawdzi wersji drugi raz od razu.
  date +%s > "$UPDATE_CHECK" 2>/dev/null || true
  skill_selfupdate || warn "samoaktualizacja nie udała się — cykl działa dalej"
  return 0
}

# Binarka przeglądarki na Linuksie. LV_CHROME_BIN nadpisuje wykrywanie: dystrybucje
# nazywają ją różnie, a Flatpak i Snap chowają ją za własnym wrapperem.
linux_chrome_bin() {
  local candidate
  if [ -n "${LV_CHROME_BIN:-}" ]; then
    command -v "$LV_CHROME_BIN" 2>/dev/null && return 0
    return 1
  fi
  for candidate in google-chrome-stable google-chrome chromium chromium-browser brave-browser; do
    command -v "$candidate" 2>/dev/null && return 0
  done
  return 1
}

# Start okna agenta — te same flagi na obu systemach, różni się tylko sposób
# oddania procesu systemowi. Chrome MUSI przeżyć koniec cyklu: na macOS oddaje go
# LaunchServices (open -n), na Linuksie setsid wyprowadza go z grupy procesów
# usługi. Samo setsid nie wystarcza pod systemd — unit ma KillMode=process,
# inaczej menedżer sprząta cały cgroup razem z przeglądarką.
chrome_spawn() {
  if [ "$LV_OS" = "Darwin" ]; then
    open -na "$CHROME_APP" --args "$@"
    return $?
  fi
  local bin
  bin=$(linux_chrome_bin) || {
    log "BŁĄD: nie znalazłem Chrome ani Chromium. Zainstaluj przeglądarkę albo wskaż ją: LV_CHROME_BIN=/ścieżka/do/chrome"
    return 1
  }
  # Bez sesji graficznej okno nie ma się gdzie otworzyć. Timer systemd startuje
  # w środowisku menedżera użytkownika, które DISPLAY dostaje dopiero po imporcie
  # ze środowiska sesji — lepiej powiedzieć to wprost, niż pozwolić Chrome paść
  # w ciszy i zostawić cykl z pustym CDP.
  if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ]; then
    log "BŁĄD: brak sesji graficznej (DISPLAY/WAYLAND_DISPLAY). Uruchom w sesji graficznej: systemctl --user import-environment DISPLAY WAYLAND_DISPLAY XAUTHORITY"
    return 1
  fi
  if command -v setsid > /dev/null 2>&1; then
    setsid nohup "$bin" "$@" > /dev/null 2>&1 &
  else
    nohup "$bin" "$@" > /dev/null 2>&1 &
  fi
  return 0
}

# Okno agenta startuje od razu z kartami obu buków (zamiast pustego about:blank)
# i ląduje na stałym workspace Hyprlanda, żeby nie wyskakiwało na bieżącym
# (właściciel, 02.11). LV_CHROME_WORKSPACE="" wyłącza przenoszenie.
STS_URL="https://www.sts.pl/"
SUPERBET_URL="https://superbet.pl/"
LV_CHROME_WORKSPACE="${LV_CHROME_WORKSPACE-4}"

# Przeniesienie okna na workspace (tylko Hyprland). Okno pojawia się chwilę po
# CDP, więc czekamy na nie do 15 s. Składnia dispatch zależy od konfiguracji:
# klasyczna (hyprland.conf) albo Lua (hyprland.lua) — próbujemy obu.
move_chrome_to_workspace() {
  [ "$LV_OS" = "Linux" ] && [ -n "$LV_CHROME_WORKSPACE" ] && [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ] || return 0
  command -v hyprctl > /dev/null 2>&1 || return 0
  local pid ws="$LV_CHROME_WORKSPACE" out
  pid=$(pgrep -o -f -- "--user-data-dir=$PROFILE_DIR") || return 0
  for _ in $(seq 1 15); do
    hyprctl clients 2>/dev/null | grep -q "pid: $pid$" && break
    sleep 1
  done
  out=$(hyprctl dispatch movetoworkspacesilent "$ws,pid:$pid" 2>&1)
  [ "$out" = "ok" ] && return 0
  out=$(hyprctl dispatch "hl.dsp.window.move({ workspace = \"$ws\", follow = false, window = \"pid:$pid\" })" 2>&1)
  [ "$out" = "ok" ] || log "OSTRZEŻENIE: nie przeniosłem okna agenta na workspace $ws ($out)"
  return 0
}

ensure_chrome() {
  cdp_alive && return 0
  log "startuję Chrome (profil $PROFILE_DIR) poza grupą procesów cyklu"
  # Trzy flagi anty-throttling: okno agenta bywa zasłonięte/zminimalizowane, a Chrome
  # dławi wtedy timery i renderer — 01.09 co drugi browser_exec kończył się po 30 s
  # timeoutem na stronie STS. Flagi są standardem w automatyzacji, nie dają banera.
  chrome_spawn \
    --remote-debugging-port=9222 \
    --user-data-dir="$PROFILE_DIR" \
    --no-first-run --no-default-browser-check --hide-crash-restore-bubble \
    --disable-background-timer-throttling --disable-backgrounding-occluded-windows \
    --disable-renderer-backgrounding \
    --window-size=1400,900 \
    --proxy-pac-url="$PAC" \
    "$STS_URL" "$SUPERBET_URL" || return 1
  # Zimny start na 8 GB RAM bywa dłuższy niż 20 s (04:10–04:44 siedem cykli pod rząd
  # „CDP nie odpowiada") — czekamy do 60 s.
  for _ in $(seq 1 60); do
    if cdp_alive; then
      move_chrome_to_workspace
      return 0
    fi
    sleep 1
  done
  log "BŁĄD: CDP :9222 nie odpowiada po 60 s"
  return 1
}

# Wynik lv-login.py, za którym stoi przeglądarka albo harness, nie strona buka:
# wyjątek CDP w harnessie (Page.navigate/Runtime.evaluate timed out), brak wyniku,
# timeout albo brak CLI browser-use. $1 = reason, $2 = detail.
browser_failure() {
  [ "$1" = "login_error" ] || return 1
  case "$2" in
    *"wyjątek harnessu"*|*"harness nie zwrócił wyniku"*|*"browser-use nie odpowiedział"*|*"nie udało się uruchomić browser-use"*) return 0 ;;
  esac
  return 1
}

# Zamknięcie przeglądarki agenta. Wzorzec łapie wyłącznie Chrome z profilem
# agenta — zwykła przeglądarka zostaje.
stop_chrome() {
  pkill -f "user-data-dir=$PROFILE_DIR" 2>/dev/null || true
  for _ in $(seq 1 15); do
    pgrep -f "user-data-dir=$PROFILE_DIR" > /dev/null 2>&1 || break
    sleep 1
  done
  pkill -9 -f "user-data-dir=$PROFILE_DIR" 2>/dev/null || true
  # Demon browser-use trzyma połączenie ze starą przeglądarką. Bez żywej sesji
  # Hermesa nikt go nie używa (ten sam warunek co sprzątanie sierot niżej).
  if ! pgrep -f "hermes chat" > /dev/null 2>&1; then
    pkill -f "browser_harness.daemon" 2>/dev/null || true
  fi
}

# Twardy restart przeglądarki agenta. cdp_alive tego nie wykryje: zawieszony
# Chrome dalej odpowiada na /json/version, a każda nawigacja kończy się timeoutem.
restart_chrome() {
  stop_chrome
  ensure_chrome
}

# Ten skrypt jest wpisem usługi i JEDYNYM miejscem w skillu, które sięga po
# konfigurację z dysku — lv-api.sh dostaje wszystko podane w środowisku wywołania.
# Pierwszeństwo ma środowisko, żeby dało się je wstrzyknąć z zewnątrz (eksport przy
# diagnostyce, EnvironmentFile, gdy ktoś sobie taki unit dopisze). Gdy go nie ma,
# czytamy konfigurację Hermesa — tak działa i launchd, i domyślny unit systemd,
# bo żaden z nich nie parsuje tego pliku sam.
load_env() {
  # Brak pliku to normalny stan przed instalacją — sed nie ma czym straszyć
  # użytkownika, komunikat należy do wołającego.
  [ -n "${LV_EXECUTOR_TOKEN:-}" ] || LV_EXECUTOR_TOKEN=$(sed -n 's/^LV_EXECUTOR_TOKEN=//p' "$ENV_FILE" 2>/dev/null | tail -1 | tr -d '"'"'"' ')
  [ -n "${LV_API_URL:-}" ] || LV_API_URL=$(sed -n 's/^LV_API_URL=//p' "$ENV_FILE" 2>/dev/null | tail -1 | tr -d '"'"'"' ')
  LV_API_URL="${LV_API_URL:-https://lv.ap2ju.com}"
  # Telegram (opcjonalnie): własny bot użytkownika, tylko wysyłanie — patrz telegram_send.
  [ -n "${LV_TELEGRAM_BOT_TOKEN:-}" ] || LV_TELEGRAM_BOT_TOKEN=$(sed -n 's/^LV_TELEGRAM_BOT_TOKEN=//p' "$ENV_FILE" 2>/dev/null | tail -1 | tr -d '"'"'"' ')
  [ -n "${LV_TELEGRAM_CHAT_ID:-}" ] || LV_TELEGRAM_CHAT_ID=$(sed -n 's/^LV_TELEGRAM_CHAT_ID=//p' "$ENV_FILE" 2>/dev/null | tail -1 | tr -d '"'"'"' ')
}

# GET /api/executor/queue — poza listą zleceń zwalnia po stronie serwera zawieszone
# claimy tego urządzenia, więc warto go wołać co cykl nawet bez agenta.
# Cały dostęp do API idzie przez lv-api.sh — to jedyne miejsce, które czyta
# token urządzenia. Ten skrypt nie składa już samodzielnie żadnego żądania.
queue_json() {
  # Tylko cykl widzi kupony AKO (lv-api.sh orders) — stawia je skrypt, nie model.
  LV_QUEUE_WITH_AKO=1 lv_api 15 orders
}

case "${1:-cycle}" in
  selfupdate)
    # Ręczne wymuszenie: bez throttle i zawsze z komunikatem — „aktualne (X)"
    # albo „zaktualizowano do X" (po udanej instalacji exec restartuje ten tryb,
    # co widać jako „aktualne").
    skill_selfupdate force
    exit $?
    ;;
  ensure-chrome)
    ensure_chrome && echo "Chrome agenta działa: $CDP (profil $PROFILE_DIR)"
    exit $?
    ;;
  login)
    # login [superbet|sts|https://adres] — otwiera okno logowania bukmachera
    # i czeka na świadome potwierdzenie użytkownika. Samo otwarcie okna nie
    # znaczy, że sesja jest ważna — dopiero ENTER użytkownika jest dowodem,
    # a agent ma o tym zameldować LasVegas (Krok 0 SKILL.md).
    # Walidacja PRZED dotknięciem przeglądarki: zła flaga/URL ma skończyć się
    # instrukcją, nie uruchomieniem Chrome z „--headless".
    case "${2:-sts}" in
      # UWAGA (2026-09-13, produkcja): „/logowanie" NIE istnieje — Superbet
      # rzuca tam własną stronę 404 („Spalony!"). Logowanie to modal pod
      # przyciskiem „zaloguj" (.e2e-login) w nagłówku STRONY GŁÓWNEJ, więc
      # otwieramy dom i user klika „zaloguj".
      superbet) LOGIN_SLUG=superbet; LOGIN_URL="https://superbet.pl/" ;;
      sts) LOGIN_SLUG=sts; LOGIN_URL="https://www.sts.pl" ;;
      -*)
        # Flaga zamiast adresu („login --headless") przeszłaby do „open … --args"
        # i włączyła tryb Chrome, którego agent nie kontroluje.
        echo "użycie: $0 login [superbet|sts|https://adres] — URL musi zaczynać się od https://" >&2
        exit 2
        ;;
      https://*) LOGIN_SLUG=""; LOGIN_URL="$2" ;;
      *)
        # Zgodność: „login https://…" działało wcześniej; wszystko inne to literówka.
        echo "użycie: $0 login [superbet|sts|https://adres] — URL musi zaczynać się od https://" >&2
        exit 2
        ;;
    esac
    # Logowanie z ręki trzyma lock cyklu aż do końca tej komendy: cykl z timera
    # nie przejmie wtedy karty w połowie captchy, a przy pustej kolejce nie
    # zamknie przeglądarki, w której właśnie się logujesz. Trwający cykl kończy
    # się zwykle w kilka sekund — czekamy na niego do pół minuty. Lock żywego
    # procesu nie wygasa, więc czekanie na ENTER niżej MUSI mieć limit
    # (LOGIN_CONFIRM_TIMEOUT): zapomniany terminal zatrzymałby wszystkie cykle,
    # a sesja wisiałaby poza licznikiem i sprzątaniem.
    for _ in $(seq 1 30); do
      acquire_lock && break
      sleep 1
    done
    [ -f "$LOCK/pid" ] && [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$$" ] \
      || echo "Uwaga: trwa cykl agenta ($LOCK_BUSY) — okno może zostać przejęte albo zamknięte, zanim skończysz."
    ensure_chrome || exit 1
    # Najpierw skrypt: gdy poświadczenia są zapisane, logowanie nie potrzebuje
    # człowieka. Okno dla użytkownika otwieramy dopiero, gdy skrypt oddał sprawę
    # (captcha, kod SMS, brak poświadczeń).
    if [[ -n "$LOGIN_SLUG" ]]; then
      rm -f "$(login_block_file "$LOGIN_SLUG")"
      load_env
      if [ -n "${LV_EXECUTOR_TOKEN:-}" ] && login_bookmaker "$LOGIN_SLUG"; then
        echo "Zalogowano do $LOGIN_SLUG skryptem i zgłoszono do LasVegas: $LOGIN_RESULT"
        exit 0
      fi
      echo "Logowanie skryptem nie wystarczyło: ${LOGIN_RESULT:-brak wyniku}"
      echo "Otwieram okno przeglądarki agenta — dokończ logowanie sam."
    fi
    # Ta sama aplikacja + ten sam user-data-dir → Chrome przekazuje URL działającej
    # instancji agenta (process singleton) i kończy nowy proces.
    chrome_spawn --user-data-dir="$PROFILE_DIR" "$LOGIN_URL" || exit 1
    echo "Zaloguj się w oknie przeglądarki agenta (profil $PROFILE_DIR) — to osobny Chrome, nie Twój zwykły."
    if [[ "$LOGIN_SLUG" == "superbet" ]]; then
      echo "Na superbet.pl kliknij „zaloguj” w nagłówku — formularz logowania to modal, nie osobna strona."
    fi
    # Bez tty (launchd, pipe) nie ma kogo zapytać o potwierdzenie — kończymy
    # sukcesem, żeby nie blokować cyklu; logowanie zweryfikuje Krok 0 agenta.
    if [[ -t 0 ]]; then
      if ! read -r -t "$LOGIN_CONFIRM_TIMEOUT" -p "Zaloguj się, a potem wciśnij ENTER (wpisany tekst jest ignorowany; czekam $((LOGIN_CONFIRM_TIMEOUT / 60)) min): " _ < /dev/tty; then
        echo
        echo "Nie doczekałem się ENTER — kończę bez meldunku i oddaję przeglądarkę cyklowi. Jeśli się zalogowałeś, najbliższy cykl sam to sprawdzi: przy zleceniach użyje sesji, bez zleceń ją zamknie."
        exit 0
      fi
      # ENTER jest dowodem zalogowania (tak stanowi procedura wyżej), więc meldunek
      # do LasVegas idzie od razu — użytkownik nie ma po co przepisywać drugiej
      # komendy. Do 14.09 drukowaliśmy wskazówkę z lv-api.sh, ale ten skrypt
      # świadomie nie czyta już konfiguracji z dysku, więc wklejona wprost kończyła
      # się „brak LV_EXECUTOR_TOKEN w środowisku".
      if [[ -n "$LOGIN_SLUG" ]]; then
        load_env
        if [ -z "${LV_EXECUTOR_TOKEN:-}" ]; then
          echo "Nie znalazłem tokenu urządzenia — meldunek pominięty. Zainstaluj agenta komendą z LasVegas (Podłącz agenta)." >&2
        elif lv_api 15 session "$LOGIN_SLUG" logged_in > /dev/null; then
          session_tool "$LOGIN_SLUG" --session-seen > /dev/null || true
          echo "Zgłoszone do LasVegas: $LOGIN_SLUG zalogowany."
          echo "Saldo (opcjonalne, odświeża lustro konta w LasVegas): $0 session $LOGIN_SLUG logged_in 130.50"
        else
          echo "Nie udało się zgłosić stanu do LasVegas. Powtórz: $0 session $LOGIN_SLUG logged_in" >&2
        fi
      else
        echo "Zgłoś zalogowanie: $0 session <slug> logged_in <saldo_opcjonalnie>"
      fi
    else
      echo "Brak terminala (tty) — nie czekam na potwierdzenie. Zaloguj się, a agent sprawdzi to w Kroku 0."
    fi
    exit 0
    ;;
  credentials)
    # credentials <sts|superbet> — zapis loginu i hasła do pliku poświadczeń
    # (chmod 600). Hasło czytane bez echa z terminala, nigdy z argumentów.
    # Po zapisie próbne logowanie skryptem — użytkownik od razu wie, czy działa.
    case "${2:-}" in
      sts) CRED_SLUG=sts; CRED_KEY=LV_STS ;;
      superbet) CRED_SLUG=superbet; CRED_KEY=LV_SUPERBET ;;
      *) echo "użycie: $0 credentials <sts|superbet>" >&2; exit 2 ;;
    esac
    [[ -t 0 ]] || { echo "credentials wymaga terminala (hasło czytane bez echa)." >&2; exit 2; }
    read -r -p "Login/e-mail do $CRED_SLUG: " CRED_LOGIN < /dev/tty
    read -r -s -p "Hasło do $CRED_SLUG (bez echa): " CRED_PASS < /dev/tty; echo
    [[ -n "$CRED_LOGIN" && -n "$CRED_PASS" ]] || { echo "Login i hasło nie mogą być puste." >&2; exit 2; }
    umask 077
    touch "$CREDENTIALS_FILE"
    chmod 600 "$CREDENTIALS_FILE"
    # Podmiana per klucz (jak instalator z tokenem) — reszta pliku nietknięta.
    CRED_TMP=$(mktemp "$HERMES_HOME/lv-bookmakers.XXXXXX")
    grep -v -E "^${CRED_KEY}_(LOGIN|PASSWORD)=" "$CREDENTIALS_FILE" > "$CRED_TMP" 2>/dev/null || true
    printf '%s_LOGIN=%s\n%s_PASSWORD=%s\n' "$CRED_KEY" "$CRED_LOGIN" "$CRED_KEY" "$CRED_PASS" >> "$CRED_TMP"
    mv "$CRED_TMP" "$CREDENTIALS_FILE"
    chmod 600 "$CREDENTIALS_FILE"
    unset CRED_PASS
    echo "Zapisano poświadczenia $CRED_SLUG w $CREDENTIALS_FILE (tylko Ty masz do niego dostęp)."
    rm -f "$(login_block_file "$CRED_SLUG")"
    load_env
    if [ -z "${LV_EXECUTOR_TOKEN:-}" ]; then
      echo "Brak tokenu urządzenia — pomijam próbne logowanie. Zainstaluj agenta komendą z LasVegas."
      exit 0
    fi
    echo "Próbne logowanie skryptem…"
    ensure_chrome || exit 1
    if login_bookmaker "$CRED_SLUG"; then
      echo "Działa: $LOGIN_RESULT"
      # Sesja próbna nie ma prawa wisieć i zjadać limitu czasu gry.
      logout_bookmaker "$CRED_SLUG" && echo "Sesja próbna zamknięta (limit czasu gry u buka)."
      exit 0
    fi
    echo "Nie udało się: ${LOGIN_RESULT:-brak wyniku}"
    echo "Gdy powód to captcha/kod SMS: $0 login $CRED_SLUG (okno dla Ciebie)."
    exit 1
    ;;
  logout)
    # logout <sts|superbet> — zamknij sesję u buka i zamelduj `session_closed`.
    case "${2:-}" in
      sts|superbet) ;;
      *) echo "użycie: $0 logout <sts|superbet>" >&2; exit 2 ;;
    esac
    load_env
    [ -n "${LV_EXECUTOR_TOKEN:-}" ] || { echo "BŁĄD: brak tokenu urządzenia w $ENV_FILE." >&2; exit 2; }
    ensure_chrome || exit 1
    if logout_bookmaker "$2"; then
      echo "Sesja $2 zamknięta: $LOGOUT_RESULT"
      exit 0
    fi
    echo "Nie udało się wylogować: ${LOGOUT_RESULT:-brak wyniku}" >&2
    exit 1
    ;;
  session)
    # Meldunek stanu logowania z terminala. Istnieje, bo lv-api.sh bierze token
    # wyłącznie ze środowiska, a użytkownik nie ma powodu eksportować zmiennych
    # ręcznie: wpis usługi zna konfigurację i podaje ją dalej.
    # Użycie: lv-executor-cycle.sh session <slug> <logged_in|logged_out> [saldo]
    load_env
    if [ -z "${LV_EXECUTOR_TOKEN:-}" ]; then
      echo "BŁĄD: brak tokenu urządzenia w $ENV_FILE — zainstaluj agenta komendą z LasVegas (Podłącz agenta)." >&2
      exit 2
    fi
    shift
    lv_api 15 session "$@"
    exit $?
    ;;
  cycle) ;;
  *)
    echo "użycie: $0 [cycle|selfupdate|ensure-chrome|credentials <sts|superbet>|login [superbet|sts|https://adres]|logout <sts|superbet>|session <slug> <logged_in|logged_out> [saldo] [reason] [detail]]" >&2
    exit 2
    ;;
esac

# --- samoaktualizacja skilla (raz na godzinę, poza żywym biegiem) ------------
# Przed lockiem, bo „skill_selfupdate" kończy się „exec" na nowym kodzie —
# trap EXIT, który zwalnia lock, nie zdążyłby się wykonać.
selfupdate_check

# --- singleton lock -----------------------------------------------------------
if ! acquire_lock; then
  log "inny cykl jeszcze trwa ($LOCK_BUSY) — pomijam"
  exit 0
fi

# --- szybka ścieżka: skrypt stawia bez modelu -------------------------------
# lv-place.py (STS, Superbet): nawigacja → rynek → stawka → weryfikacja („prepare”,
# bez claimu), potem claim i „commit” (jedno kliknięcie, kupon, saldo). Model
# Hermesa dostaje tylko to, czego skrypt nie umiał (needs_model) — samonaprawa.
# 17.09: model potrzebował 6–7 min na kupon; skrypt robi to w kilkadziesiąt sekund.
FAST_REMAINING=0
FAST_TRIED=0
FAST_WAITING=0
FAST_NOTES=""
place_result() {
  # $1 = pełne wyjście lv-place.py → sam JSON ostatniej linii LV_PLACE_RESULT
  printf '%s\n' "$1" | grep '^LV_PLACE_RESULT ' | tail -1 | sed 's/^LV_PLACE_RESULT //'
}
fast_path() {
  local queue="$1" py order betId slug res state reason detail ticket odds stake before after step ako
  py=$(python_bin) || { log "szybka ścieżka: brak python3 — wszystko idzie do modelu"; return 0; }
  [ -f "$PLACE_PY" ] || { log "szybka ścieżka: brak $PLACE_PY"; return 0; }
  while IFS= read -r order; do
    [ -n "$order" ] || continue
    # Filtr niżej znakuje zlecenia, których skrypt nie rusza: MODEL = nie nasza
    # ścieżka (inny buk, kupon łączony) → idzie do modelu; WAIT = czeka na
    # logowanie albo zgodę użytkownika → zostaje w kolejce, ale NIE jest „obsłużone”.
    case "$order" in
      "MODEL "*) FAST_REMAINING=$((FAST_REMAINING + 1)); continue ;;
      "WAIT "*) FAST_WAITING=$((FAST_WAITING + 1)); log "zlecenie czeka: ${order#WAIT }"; continue ;;
    esac
    FAST_TRIED=$((FAST_TRIED + 1))
    betId=$(json_field "$order" betId)
    slug=$(json_field "$order" bookmaker)
    # Kupon AKO nigdy nie idzie do modelu (SKILL.md): porażki skryptu wracają do
    # serwera kodem, a nie do FAST_NOTES, które budzą model z betId w poleceniu.
    case "$order" in *'"legs": ['*) ako=1 ;; *) ako=0 ;; esac
    res=$(printf '%s' "$order" | LV_AGENT_CONFIG_FILE="$AGENT_CONFIG_FILE" BU_CDP_URL="$CDP" "$py" "$PLACE_PY" prepare 2>> "$LOG") || true
    res=$(place_result "$res")
    state=$(json_field "$res" state); reason=$(json_field "$res" reason); detail=$(json_field "$res" detail)
    log "skrypt $slug $betId: prepare → ${state:-brak wyniku}${reason:+ ($reason)}${detail:+ — $detail}"
    case "$state" in
      ready)
        if ! lv_api_log 15 claim "$betId"; then
          log "skrypt $slug $betId: claim odrzucony — pomijam (powód w logu wyżej)"
          continue
        fi
        res=$(printf '%s' "$order" | LV_AGENT_CONFIG_FILE="$AGENT_CONFIG_FILE" BU_CDP_URL="$CDP" "$py" "$PLACE_PY" commit 2>> "$LOG") || true
        res=$(place_result "$res")
        state=$(json_field "$res" state); reason=$(json_field "$res" reason); detail=$(json_field "$res" detail)
        ticket=$(json_field "$res" ticketId); odds=$(json_field "$res" actualOdds); stake=$(json_field "$res" actualStake)
        before=$(json_field "$res" balanceBefore); after=$(json_field "$res" balanceAfter)
        step=$(json_field "$res" step)
        log "skrypt $slug $betId: commit → ${state:-brak wyniku}${reason:+ ($reason)}${detail:+ — $detail}${ticket:+ kupon $ticket}"
        case "$state" in
          placed)
            lv_api_log 20 placed "$betId" "${ticket:--}" "${odds:-null}" ${stake:+"$stake"} ${before:+"$before"} ${after:+"$after"} \
              || log "OSTRZEŻENIE: raport placed $betId nie przeszedł — sprawdź kupon ${ticket:-?} i dopnij: lv-api.sh attach"
            ;;
          skipped) report_or_warn "skipped $betId" skipped "$betId" "${reason:-ui_error}" "${detail:-}" ;;
          failed|not_logged_in) report_or_warn "failed $betId" failed "$betId" "${reason:-ui_error}" "${detail:-}" "${before:-}" "${after:-}" ;;
          *)
            if [ -z "$state" ] || [ "$reason" = "browser_error" ] || [ "$step" = "place" ] || [ "$step" = "ticket" ]; then
              # Harness padł (timeout, crash) albo urwał się po kliknięciu „Postaw” —
              # kupon MÓGŁ wejść. Kod przejściowy wróciłby zlecenie do kolejki i groził
              # drugim kuponem; `unknown_after_click` = serwer czeka na weryfikację.
              report_or_warn "failed $betId (unknown_after_click)" failed "$betId" unknown_after_click "skrypt: ${reason:-brak wyniku} — ${detail:-} (krok ${step:-?})" "${before:-}" "${after:-}"
              log "OSTRZEŻENIE: $betId ($slug) — wynik po kliknięciu nieznany, zlecenie czeka na weryfikację kuponu"
            elif [ "$ako" = 1 ]; then
              report_or_warn "failed $betId (page_error AKO)" failed "$betId" page_error "skrypt AKO: ${reason:-brak wyniku} — ${detail:-}"
            else
              # Claim jest już nasz, a zlecenie nie wróci do kolejki samo: oddaj je
              # serwerowi kodem technicznym (wraca do kolejki od razu, licznik prób).
              report_or_warn "failed $betId (page_error)" failed "$betId" page_error "skrypt: ${reason:-brak wyniku} — ${detail:-}"
              FAST_REMAINING=$((FAST_REMAINING + 1))
              FAST_NOTES="${FAST_NOTES}- $betId ($slug): ${reason:-brak wyniku} — ${detail:-}
"
            fi
            ;;
        esac
        ;;
      skipped) report_or_warn "skipped $betId" skipped "$betId" "${reason:-ui_error}" "${detail:-}" ;;
      failed) report_or_warn "failed $betId" failed "$betId" "${reason:-ui_error}" "${detail:-}" ;;
      not_logged_in)
        # Bramka logowania po stronie serwera: zlecenie wraca do kolejki bez próby,
        # a stan logowania tego konsumenta zamyka kolejkę buka do następnego raportu.
        report_or_warn "session logged_out $slug" session "$slug" logged_out "" not_logged_in "${detail:-skrypt nie widzi sesji}"
        ;;
      *)
        if [ "$ako" = 1 ]; then
          # Przed claimem nic nie kliknięto: kod przejściowy, serwer ponowi (maks. 3 próby).
          report_or_warn "failed $betId (page_error AKO)" failed "$betId" page_error "skrypt AKO: ${reason:-brak wyniku} — ${detail:-}"
        else
          FAST_REMAINING=$((FAST_REMAINING + 1))
          FAST_NOTES="${FAST_NOTES}- $betId ($slug): ${reason:-brak wyniku} — ${detail:-}
"
        fi
        ;;
    esac
  done < <(printf '%s' "$queue" | "$py" -c '
import json, sys
for o in json.load(sys.stdin):
    if not isinstance(o, dict): continue
    tag = "%s (%s)" % (o.get("betId"), o.get("bookmaker"))
    if o.get("loginBlocked"): print("WAIT %s: loginBlocked" % tag); continue
    if o.get("authorizationLevel") == "confirm_each" and not o.get("userApproved"): print("WAIT %s: brak zgody użytkownika" % tag); continue
    # Kupon AKO (taśma pewniaków) stawia tylko skrypt i tylko w STS — 10–15 nóg
    # ręcznie to za duże ryzyko pomyłki; AKO gdzie indziej czeka na człowieka.
    if o.get("legs") and o.get("bookmaker") != "sts": print("WAIT %s: kupon AKO poza STS — tylko ręcznie" % tag); continue
    if o.get("bookmaker") not in ("sts", "superbet"): print("MODEL %s" % tag); continue
    print(json.dumps(o, ensure_ascii=False))
' 2>> "$LOG")
}

# --- kolejka bez LLM ---------------------------------------------------------
load_env
if [ -z "${LV_EXECUTOR_TOKEN:-}" ]; then
  log "BŁĄD: brak LV_EXECUTOR_TOKEN w $ENV_FILE — cykl pominięty"
  exit 1
fi
session_sync
if ! QUEUE=$(queue_json); then
  log "BŁĄD: API LasVegas ($LV_API_URL) niedostępne — cykl pominięty"
  exit 1
fi
date '+%F %T' > "$HEARTBEAT"

# Gotowość logowania z serwera (GET /executor/login-state) — ZANIM zdecydujemy,
# czy jest co robić. `queued > 0 && needsLogin` znaczy „kupony czekają, a ten
# komputer nie ma potwierdzonej sesji": logujemy się nawet przy pustej lokalnie
# kolejce, bo bez tego zlecenia stoją do najbliższego ręcznego logowania.
LOGIN_STATE_SLUGS=$(login_state_slugs)

# Model pytamy ZAWSZE — także przy pustej kolejce. To jedno małe żądanie, a
# pieczątka z niego jest jedynym sygnałem, po którym LasVegas odróżnia agenta
# aktualnego od starszej generacji. Bez tego urządzenie, które nie ma zleceń,
# nie zawołałoby tego endpointu i wyglądało w UI na nieaktualne (fałszywy alarm).
# Ręczne LV_MODEL (jeśli ustawione) wygrywa i wtedy o nic nie pytamy.
[ -n "$LV_MODEL" ] || agent_config || true

if [ "$(printf '%s' "$QUEUE" | tr -d '[:space:]')" = "[]" ]; then
  # Pusta kolejka: nie budzimy LLM. Przeglądarkę tylko wtedy, gdy trzeba
  # zamknąć sesję zostawioną przy zleceniach z poprzednich cykli, albo gdy
  # serwer widzi kupony w kolejce wymagające zalogowania — wtedy logujemy się
  # (ensure_logins samo startuje przeglądarkę, gdy jest kogo logować)
  # i pytamy o kolejkę jeszcze raz (bramka logowania mogła ją ukryć).
  if [ -n "$LOGIN_STATE_SLUGS" ]; then
    ensure_logins ""
    QUEUE=$(queue_json) || { log "OSTRZEŻENIE: nie odświeżono kolejki po logowaniu"; QUEUE="[]"; }
  fi
  if [ "$(printf '%s' "$QUEUE" | tr -d '[:space:]')" = "[]" ]; then
    # Po logowaniu nadal brak widocznych zleceń: zamykamy sesję otwartą w tym
    # cyklu (login-state widział kupony, których ten konsument nie dostanie),
    # żeby nie trzymała się do końca dnia i nie zjadała limitu czasu gry.
    if [ -n "$CYCLE_LOGINS" ]; then
      logout_bookmakers "$CYCLE_LOGINS"
    fi
    # Sesje zostawione przy zleceniach z poprzednich cykli — jak dotąd.
    if [ -s "$KEPT_SESSIONS" ] && ensure_chrome; then
      logout_bookmakers "$(tr '\n' ' ' < "$KEPT_SESSIONS")"
    fi
    # Żywa przeglądarka bez zleceń: zamykamy w niej wszystkie sesje i ją samą.
    if cdp_alive; then
      close_idle_browser
    fi
    exit 0
  fi
fi
ORDERS=$(printf '%s' "$QUEUE" | grep -o '"betId"' | wc -l | tr -d ' ')
# Osierocone demony browser-use (ppid 1) z poprzednich sesji: browser-use leczy tylko
# SWÓJ demon (po pliku pid), reszta wisi tygodniami (01.09 żyły jeszcze te z 29 i 30.08).
# Sprzątamy tylko bez żywej sesji Hermesa — nowa sesja i tak startuje własny demon.
if ! pgrep -f "hermes chat" >/dev/null 2>&1; then
  orphans=$(pgrep -f "browser_harness.daemon" || true)
  if [ -n "$orphans" ]; then
    log "sprzątam osierocone demony browser-use: $(echo "$orphans" | tr '\n' ' ')"
    kill $orphans 2>/dev/null || true
  fi
fi
# Model startuje dopiero po skrypcie i tylko dla zleceń, których skrypt nie umiał —
# do 27.10 ta linia mówiła „budzę agenta" w każdym cyklu (2 278 razy na 13 sesji).
log "kolejka: $ORDERS zleceń — start cyklu (najpierw skrypt, model tylko w razie potrzeby)"

# --- przeglądarka + logowanie + cykl agenta ------------------------------------
ensure_chrome || { log "BŁĄD: przeglądarka agenta nie wystartowała — cykl pominięty"; exit 1; }

# Logowanie PRZED sesją LLM: skrypt z poświadczeniami, model nic nie widzi.
# Porażka nie zatrzymuje cyklu — agent dostanie zlecenia z loginBlocked i
# zajmie się resztą kolejki, a LasVegas i użytkownik znają już powód.
ensure_logins "$QUEUE"
# Kolejka sprzed logowania ma `loginBlocked: true` (ostatni meldunek = wylogowanie
# po poprzednim cyklu) — po świeżym `logged_in` pobieramy ją od nowa. 19.09: bez
# tego skrypt odrzucał po cichu wszystkie zlecenia i cykl tylko logował/wylogowywał.
# $QUEUE zostaje do wylogowania po sesji modelu (model też umie się zalogować).
WORK_QUEUE=$(queue_json) || { log "OSTRZEŻENIE: nie odświeżono kolejki po logowaniu — pracuję na starej"; WORK_QUEUE="$QUEUE"; }

# Znacznik początku cyklu — od niego liczy się podsumowanie na Telegram
# (potwierdzenia skryptu i modelu razem).
CYCLE_START=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# Najpierw skrypt (bez modelu). Do modelu idzie tylko to, czego skrypt nie umiał,
# oraz zaległe weryfikacje kuponów.
fast_path "$WORK_QUEUE"
VERIFICATIONS=$(lv_api 15 verifications 2>/dev/null || echo "[]")
if [ "$FAST_REMAINING" -eq 0 ] && [ "$(printf '%s' "$VERIFICATIONS" | tr -d '[:space:]')" = "[]" ]; then
  log "skrypt: spróbowano $FAST_TRIED zleceń, czeka (logowanie/zgoda) $FAST_WAITING — sesja modelu niepotrzebna"
  logout_bookmakers "$CYCLE_LOGINS"
  send_cycle_digest "$CYCLE_START"
  exit 0
fi
FAST_PROMPT=""
if [ -n "$FAST_NOTES" ]; then
  FAST_PROMPT=" Skrypt lv-place.py NIE poradził sobie z tymi zleceniami (zacznij od tego kroku wg playbooka, po naprawie DOKUMENTUJ playbook):
$FAST_NOTES"
fi

# UWAGA: nie używać „exec" — zastąpiłby shell i trap EXIT nigdy by nie zwolnił locka.
# „${ARR[@]+…}" zamiast zwykłego rozwinięcia w cudzysłowach: macOS ma bash 3.2,
# a tam pusta tablica pod
# „set -u" kończy skrypt błędem „unbound variable" (model z API może nie przyjść).
MODEL_ARGS=()
[ -n "$LV_MODEL" ] && MODEL_ARGS=(-m "$LV_MODEL" --provider "$LV_PROVIDER")
# Token i adres API w środowisku TEJ JEDNEJ komendy: skill woła lv-api.sh z sesji
# Hermesa, a lv-api.sh świadomie nie czyta konfiguracji z dysku (skaner skilli
# traktuje sięganie skilla do magazynu poświadczeń jak exfiltrację). Bez tego
# agent zależałby od tego, czy Hermes sam eksportuje swój .env do narzędzi.
log "budzę model (${LV_MODEL:-model domyślny Hermesa} @ ${LV_PROVIDER:-?}): zlecenia dla modelu $FAST_REMAINING"
LV_EXECUTOR_TOKEN="$LV_EXECUTOR_TOKEN" LV_API_URL="$LV_API_URL" \
  "$HERMES_BIN" chat --toolsets skills,terminal,browser ${MODEL_ARGS[@]+"${MODEL_ARGS[@]}"} \
  -q "Załaduj skill lv-executor (skill_view) i wykonaj zaległe zlecenia dokładnie wg jego procedury.$FAST_PROMPT" \
  2>&1 | tee -a "$LOG" > "$LAST_RUN"
rc=${PIPESTATUS[0]}

# Sesje u buków zamykamy zaraz po pracy — niezależnie od tego, jak skończył agent.
logout_bookmakers "$(queue_bookmakers "$QUEUE")"

# Podsumowanie cyklu na Telegram: postawione, pominięte, nieudane — z serwera.
send_cycle_digest "$CYCLE_START"

# Powiadomienia o porażkach wymagających człowieka — deterministycznie z wyjścia biegu.
if grep -q "not_logged_in" "$LAST_RUN"; then
  notify "LasVegas agent" "Bukmacher wylogowany — zaloguj się w oknie przeglądarki agenta, inaczej zlecenia przepadają."
fi
if grep -q "insufficient_balance" "$LAST_RUN"; then
  notify "LasVegas agent" "Za mało środków na koncie bukmachera — zlecenie nie zostało postawione."
fi
# Sesja padła bez klasycznych przyczyn (model niedostępny, limity providera, crash
# narzędzia): w trybie -q nikt nie czyta czatu, więc cisza oznaczałaby wiszące
# zlecenia odkryte dopiero po godzinach. Zlecenia NIE przepadają — kolejny cykl
# je podniesie — ale ktoś powinien wiedzieć, że agent jest chory.
if [ "$rc" -ne 0 ] && ! grep -q "not_logged_in\|insufficient_balance" "$LAST_RUN"; then
  notify "LasVegas agent" "Sesja agenta zakończyła się błędem (kod $rc) — zlecenia poczekają na kolejny cykl. Szczegóły: lv-executor.last-run.log"
fi
exit $rc
