#!/usr/bin/env bash
# lv-api.sh — helpery API LasVegas dla agenta egzekutora (lv-executor).
# Ustawienia: LV_API_URL (default https://lv.ap2ju.com), LV_EXECUTOR_TOKEN (wymagany).
set -euo pipefail

# Token urządzenia bierze się WYŁĄCZNIE ze środowiska — ten skrypt nie czyta
# żadnego pliku z sekretami. Wstrzykuje je ten, kto go woła: lv-executor-cycle.sh
# (usługa systemd albo launchd, ma je z konfiguracji usługi) albo sesja Hermesa,
# bo proces agenta przekazuje narzędziom swoje środowisko.
#
# To decyzja projektowa, nie kosmetyka. Skill instalowany ze źródła
# społecznościowego, który sam sięga do magazynu poświadczeń agenta, ma sygnaturę
# exfiltracji i dokładnie tak ocenia go skaner skilli Hermesa (reguła
# hermes_env_access): werdykt DANGEROUS, instalacja zablokowana, a --force tego
# nie przebija. Blokowało to instalację każdemu nowemu użytkownikowi (14.09).
LV_API_URL="${LV_API_URL:-https://lv.ap2ju.com}"
BASE="$LV_API_URL/api/executor"

# Limit czasu na pojedyncze żądanie. Domyślnie brak (tak jak dotąd — nie zmieniamy
# zachowania istniejącym wywołaniom). Cykl agenta ustawia LV_API_TIMEOUT=15:
# bez limitu zawieszone połączenie trzyma lock i blokuje kolejne przebiegi.
#
# Brak tokenu to TWARDY błąd wykrywany na STARCIE komendy („require_token" przy
# „case" niżej). Sprawdzenie NIE może stać w „auth_header": to wywołanie stoi
# w „$(…)", więc „exit 2" kończyłoby tylko podpowłokę, komunikat leciał na
# stderr, a curl poszedłby BEZ nagłówka (401 zamiast czytelnej instrukcji).
require_token() {
  if [[ -z "${LV_EXECUTOR_TOKEN:-}" ]]; then
    # Ścieżkę do konfiguracji Hermesa składamy w locie i tylko po to, żeby ją
    # użytkownikowi POKAZAĆ — skrypt tego pliku nie otwiera.
    local hermes_dir="${HERMES_HOME:-$HOME/.hermes}"
    {
      echo "BŁĄD: brak LV_EXECUTOR_TOKEN w środowisku."
      echo "  Agent i usługa: wołaj komendy przez lv-executor-cycle.sh — on wstrzykuje token."
      echo "  Ręcznie w terminalu (raz na sesję powłoki):"
      echo "    set -a; . \"$hermes_dir/.env\"; set +a"
      echo "  Gdy tego pliku nie ma: zainstaluj agenta komendą z LasVegas (Podłącz agenta)."
    } >&2
    exit 2
  fi
}

# Nagłówek buduje się dopiero po sprawdzeniu tokenu („require_token").
auth_header() {
  printf 'Authorization: Bearer %s' "$LV_EXECUTOR_TOKEN"
}

# JEDYNE miejsce w tym skillu, które rozmawia z API LasVegas i jedyne, które
# dotyka tokenu urządzenia. Nagłówek powstaje w „auth_header", więc token nigdy
# nie stoi w linii polecenia curl — dzięki temu da się go prześwietlić w jednym
# miejscu zamiast szukać po całym skillu. Nowe wywołania API dopisuj TUTAJ.
# „--fail-with-body” (curl ≥ 7.76): kod wyjścia jak przy „-f”, ale treść błędu
# zostaje na stdout — bez tego 404 z API było nieme i agent pisał własnego
# klienta HTTP, żeby zobaczyć „Nie znaleziono zlecenia do potwierdzenia”
# (17.09). Starszy curl dostaje zwykłe „-f”.
if curl --fail-with-body --version > /dev/null 2>&1; then
  CURL_FAIL="--fail-with-body"
else
  CURL_FAIL="-f"
fi
api_curl() {
  if [[ -n "${LV_API_TIMEOUT:-}" ]]; then
    curl "$CURL_FAIL" -sS --max-time "$LV_API_TIMEOUT" "$@"
  else
    curl "$CURL_FAIL" -sS "$@"
  fi
}

# Raporty końcowe (placed/failed/skipped/attach/verify/session) ponawiamy dwa
# razy na przejściowych błędach sieci/5xx. To bezpieczne: raport jest terminalny,
# a ponowienie po utraconej odpowiedzi może co najwyżej dostać 404 (zlecenie
# już zamknięte) — nigdy nie stawia drugiego kuponu. `claim` i `orders` NIE
# korzystają z retry: ponowienie claimu to inna operacja.
api_curl_report() {
  if [[ -n "${LV_API_TIMEOUT:-}" ]]; then
    curl "$CURL_FAIL" -sS --max-time "$LV_API_TIMEOUT" --retry 2 --retry-delay 1 "$@"
  else
    curl "$CURL_FAIL" -sS --retry 2 --retry-delay 1 "$@"
  fi
}

# Bezpieczne kodowanie łańcucha JSON (ucina/escapuje znaki nowej linii i taby
# z komunikatów DOM bukmachera — samo `sed` zostawiało surowe \n i psuło JSON).
json_quote() {
  if command -v python3 > /dev/null 2>&1; then
    python3 -c 'import json, sys; sys.stdout.write(json.dumps(sys.argv[1], ensure_ascii=False))' "$1"
  else
    local esc
    esc=$(printf '%s' "$1" | tr '\r\n\t' '   ' | sed 's/\\/\\\\/g; s/"/\\"/g')
    printf '"%s"' "$esc"
  fi
}

# KAŻDA gałąź nazywa swoje argumenty jawnie (betId=$2, …) zamiast wstawiać
# „$1"/„$2" prosto do URL-a i ciała żądania.
#
# Ten skrypt zawiódł dokładnie na liczeniu pozycji: „$1" to NAZWA KOMENDY, a
# mimo to trafiało do adresu jako identyfikator zlecenia. Agent wołał
# „POST /queue/skipped/confirm" i „POST /queue/placed/confirm" zamiast
# „POST /queue/<betId>/confirm"; serwer dostawał status w miejscu UUID-a,
# odpowiadał błędem, potwierdzenie nigdy nie dochodziło, zlecenie wracało do
# kolejki i przy każdym podejściu otwierało nowe okno przeglądarki.
# Produkcja 31.08: 28 takich wywołań w 3 godziny, ani jednego poprawnego.
#
# Nazwane zmienne są tu warte swojej długości: przy pieniądzach „która to była
# pozycja" nie może być pytaniem, na które trzeba odpowiadać z pamięci.
cmd="${1:-help}"

# Każda komenda poza pomocą wymaga tokenu. To sprawdzenie stoi na poziomie
# WYKONANIA komendy, a nie w „auth_header" — powód w komentarzu przy nim.
case "$cmd" in
  orders|claim|placed|attach|failed|skipped|kill-switch|verifications|verify|status|agent-config|session|session-policy|digest|overlay|login-state)
    require_token
    ;;
esac

case "$cmd" in
  orders)
    # Kupon AKO (zlecenie z `legs`) stawia wyłącznie skrypt cyklu — tylko cykl woła
    # `orders` z LV_QUEUE_WITH_AKO=1 (zmienna na jedno wywołanie, model jej nie
    # dziedziczy). Model pytający sam nie widzi AKO wcale: mur zamiast zdania w
    # SKILL.md, bo 10–15 nóg klikanych ręcznie przy prawdziwych pieniądzach to za
    # duże ryzyko pomyłki.
    queue=$(api_curl -H "$(auth_header)" "$BASE/queue") || { rc=$?; printf '%s' "${queue:-}"; exit "$rc"; }
    if [ "${LV_QUEUE_WITH_AKO:-0}" = "1" ] || ! command -v python3 > /dev/null 2>&1; then
      printf '%s' "$queue"
    else
      printf '%s' "$queue" | python3 -c '
import json, sys
raw = sys.stdin.read()
try:
    data = json.loads(raw)
except ValueError:
    data = None
if isinstance(data, list):
    sys.stdout.write(json.dumps([o for o in data if not (isinstance(o, dict) and o.get("legs"))], ensure_ascii=False))
else:
    sys.stdout.write(raw)
'
    fi
    ;;
  claim)
    # claim <betId>
    betId="$2"
    api_curl -X POST -H "$(auth_header)" "$BASE/queue/$betId/claim"
    ;;
  placed)
    # placed <betId> <ticketId|-> <actualOdds> [actualStake] [balanceBefore] [balanceAfter]
    #
    # Salda są opcjonalne składniowo, ale gdy playbook je odczytał — PODAJ OBA.
    # Serwer porównuje „ile wg naszych ksiąg miało ubyć" z „ile realnie ubyło"
    # (reconcileBalances) i przy rozjeździe WYŁĄCZA regułę auto-place. Bez sald
    # ten bezpiecznik dla toru agenta nie istnieje, a lustro salda konta w
    # LasVegas nigdy się nie odświeża. Liczby z kropką: „Depozyt 130,50 zł" → 130.50.
    # Brak numeru kuponu w UI/sieci → podaj „-” (pole pominięte). NIGDY betId:
    # fałszywy numer psuje weryfikację, podsumowania i porównanie z kontem
    # (17.09: agent wpisał betId jako numer kuponu „w ostateczności”).
    betId="$2"
    ticketId="$3"
    actualOdds="${4:-null}"
    actualStake="${5:-}"
    balanceBefore="${6:-}"
    balanceAfter="${7:-}"
    if [[ -n "$ticketId" && "$ticketId" != "-" && "$ticketId" != "$betId" ]]; then
      body=$(printf '{"success":true,"ticketId":"%s","actualOdds":%s,"aborted":false' \
        "$ticketId" "$actualOdds")
    else
      body=$(printf '{"success":true,"actualOdds":%s,"aborted":false' "$actualOdds")
    fi
    [[ -n "$actualStake" ]] && body="$body,\"actualStake\":$actualStake"
    [[ -n "$balanceBefore" ]] && body="$body,\"balanceBefore\":$balanceBefore"
    [[ -n "$balanceAfter" ]] && body="$body,\"balanceAfter\":$balanceAfter"
    body="$body}"
    api_curl_report -X POST -H "$(auth_header)" -H "Content-Type: application/json" \
      -d "$body" "$BASE/queue/$betId/confirm"
    ;;
  attach)
    # attach <betId> <ticketId> <actualOdds> [actualStake] [balanceBefore] [balanceAfter]
    #
    # „placed” zwrócił 404, a kupon JEST na koncie (saldo spadło, numer kuponu
    # w „Moje kupony”): serwer zamknął zlecenie w trakcie biegu (rozszerzenie,
    # kill switch, gwizdek). To dopina dowód kuponu do zamkniętego zlecenia —
    # niczego nie stawia. Zlecenie z innym kuponem → 409; z tym samym → OK.
    betId="$2"
    ticketId="$3"
    actualOdds="${4:-null}"
    body=$(printf '{"ticketId":"%s","actualOdds":%s' "$ticketId" "$actualOdds")
    [[ -n "${5:-}" ]] && body="$body,\"actualStake\":$5"
    [[ -n "${6:-}" ]] && body="$body,\"balanceBefore\":$6"
    [[ -n "${7:-}" ]] && body="$body,\"balanceAfter\":$7"
    body="$body}"
    api_curl_report -X POST -H "$(auth_header)" -H "Content-Type: application/json" \
      -d "$body" "$BASE/queue/$betId/attach"
    ;;
  failed)
    # failed <betId> <reason> [detail] [balanceBefore] [balanceAfter]
    # Detail jest tak samo ważny jak przy „skipped": 01.09 agent zgłosił
    # „bookmaker_limit 'Dzienny limit czasu gry osiągnięty'", a bez tego pola
    # w LasVegas został STARY detail z poprzedniej porażki (o dwóch nogach kuponu).
    # Salda (opcjonalne) zasilają serwerowy „dowód saldowy": jeśli potwierdzenie
    # padło, a saldo spadło o ~stawkę, serwer oznacza PLACED zamiast retraju.
    betId="$2"
    reason="$3"
    body=$(printf '{"success":false,"aborted":false,"reason":%s' "$(json_quote "$reason")")
    [[ -n "${4:-}" ]] && body="$body,\"reasonDetail\":$(json_quote "$4")"
    [[ -n "${5:-}" ]] && body="$body,\"balanceBefore\":$5"
    [[ -n "${6:-}" ]] && body="$body,\"balanceAfter\":$6"
    body="$body}"
    api_curl_report -X POST -H "$(auth_header)" -H "Content-Type: application/json" \
      -d "$body" "$BASE/queue/$betId/confirm"
    ;;
  skipped)
    # skipped <betId> <reason> [detail] — świadome pominięcie (odds_drift, market_mismatch…)
    betId="$2"
    reason="$3"
    body=$(printf '{"success":false,"aborted":true,"reason":%s' "$(json_quote "$reason")")
    [[ -n "${4:-}" ]] && body="$body,\"reasonDetail\":$(json_quote "$4")"
    body="$body}"
    api_curl_report -X POST -H "$(auth_header)" -H "Content-Type: application/json" \
      -d "$body" "$BASE/queue/$betId/confirm"
    ;;
  kill-switch)
    # exit 0 = wolno stawiać; exit 1 = wstrzymane (halted albo reguła buka wyłączona)
    status=$(api_curl -H "$(auth_header)" "$BASE/kill-switch")
    halted=$(printf '%s' "$status" | sed -n 's/.*"halted"[[:space:]]*:[[:space:]]*\(true\|false\).*/\1/p')
    if [[ "$halted" == "true" ]]; then
      echo "$status"
      exit 1
    fi
    echo "$status"
    exit 0
    ;;
  verifications)
    # Lista zleceń do WERYFIKACJI: próba padła bez potwierdzenia, więc kupon
    # mógł wejść u buka. Rozstrzygnij po otwartych kuponach / saldzie, potem „verify".
    api_curl -H "$(auth_header)" "$BASE/queue/verify"
    ;;
  verify)
    # verify <betId> <placed:true|false> [ticketId] [detail]
    # placed=true  → kupon JEST na koncie (znalazłeś go w otwartych zakładach);
    # placed=false → kuponu NIE MA (saldo bez zmian) → zlecenie wróci do kolejki.
    betId="$2"
    placed="$3"
    body=$(printf '{"placed":%s' "$placed")
    [[ -n "${4:-}" ]] && body="$body,\"ticketId\":$(json_quote "$4")"
    [[ -n "${5:-}" ]] && body="$body,\"reasonDetail\":$(json_quote "$5")"
    body="$body}"
    api_curl_report -X POST -H "$(auth_header)" -H "Content-Type: application/json" \
      -d "$body" "$BASE/queue/$betId/verify"
    ;;
  status)
    api_curl -H "$(auth_header)" "$BASE/kill-switch"
    ;;
  agent-config)
    # Model, na którym ma pracować agent egzekutora (provider + model).
    # Serwer jest jedynym źródłem prawdy: zmiana modelu — także wycofanie go
    # przez dostawcę — nie wymaga dotykania skryptów na maszynie.
    # Opcjonalny $2 to meldunek o tym komputerze (skill=…&os=…&creds=…&telegram=…),
    # składany przez device_report w cyklu — patrz tam, co i po co idzie.
    report="${2:-}"
    api_curl -H "$(auth_header)" "$BASE/agent-config${report:+?$report}"
    ;;
  overlay)
    # overlay <bookmaker> <label> [selector] [buttonText] [action]
    #
    # Zgłoszenie okna (cookies, promocja, ekran powitalny), które trzeba było
    # zamknąć, żeby dojść do kuponu albo formularza logowania. Rejestr jest
    # wspólny dla wszystkich użytkowników: od następnego cyklu zamyka je skrypt
    # logowania (lv-login.py) — model nie musi tego odkrywać od nowa. Podaj
    # selektor CSS elementu do kliknięcia ALBO tekst przycisku (regex, np.
    # „^Zamknij”); akcja: click (domyślna), remove (usuń element), escape.
    bookmaker="${2:-}"
    label="${3:-}"
    [[ -n "$bookmaker" && -n "$label" ]] || { echo "BŁĄD: overlay wymaga sluga bukmachera i opisu okna." >&2; exit 2; }
    body=$(printf '{"bookmaker":%s,"label":%s' "$(json_quote "$bookmaker")" "$(json_quote "$label")")
    [[ -n "${4:-}" ]] && body="$body,\"selector\":$(json_quote "$4")"
    [[ -n "${5:-}" ]] && body="$body,\"buttonText\":$(json_quote "$5")"
    [[ -n "${6:-}" ]] && body="$body,\"action\":$(json_quote "$6")"
    body="$body}"
    api_curl -X POST -H "$(auth_header)" -H "Content-Type: application/json" \
      -d "$body" "$BASE/overlays"
    ;;
  session-policy)
    # Czy po pracy wylogować się z buka — ustawienie z panelu bukmachera w
    # LasVegas (domyślnie tak: limit czasu gry). Cykl czyta to przed wylogowaniem.
    api_curl -H "$(auth_header)" "$BASE/session-policy"
    ;;
  login-state)
    # Stan logowania per buk razem z liczbą zleceń czekających w kolejce:
    # `{"bookmakers":[{bookmaker, loginState, fresh, blocked, queued, needsLogin}]}`.
    # Cykl pyta o to na starcie, żeby zalogować się, gdy są kupony do postawienia
    # (`queued > 0 && needsLogin`) — także przy pustej lokalnie kolejce, gdzie
    # `orders` nic nie pokaże i nikt nie zaraportowałby logowania.
    api_curl -H "$(auth_header)" "$BASE/login-state"
    ;;
  digest)
    # digest <sinceISO> — co TO urządzenie potwierdziło od podanej chwili
    # (postawione/pominięte/nieudane), z gotowymi polskimi liniami `line`.
    # Cykl wysyła je na Telegram przez `hermes send`.
    since="${2:-}"
    [[ -n "$since" ]] || { echo "BŁĄD: digest wymaga daty ISO (np. 2026-09-17T18:00:00Z)." >&2; exit 2; }
    api_curl -H "$(auth_header)" "$BASE/digest?since=$(printf '%s' "$since" | sed 's/+/%2B/g; s/:/%3A/g')"
    ;;
  session)
    # session <bookmaker> <logged_in|logged_out> [balance] [reason] [detail]
    #
    # Meldunek stanu logowania u bukmachera (Krok 0 procedury): LasVegas wie,
    # że urządzenie ma świeżą sesję u tego buka, ZANIM pójdzie zlecenie.
    # Bramka kolejki czyta ten raport PER KONSUMENT: „logged_in" starzeje się
    # po 30 min, „logged_out" flaguje zlecenia buka („loginBlocked: true",
    # claim = 404) do następnego raportu agenta. Sondowani bukmacherzy:
    # superbet, sts — pozostali przechodzą bez raportu.
    # Saldo opcjonalne, liczba z kropką: „130,50 zł" → 130.50; pusty łańcuch
    # ("") = brak salda. Przy logged_out podaj POWÓD z lv-login.py (captcha,
    # two_factor, bad_credentials, no_credentials, login_form_not_found,
    # login_error, not_logged_in) i detail — LasVegas z tego robi powiadomienie
    # i baner „zaloguj agenta"; bez powodu użytkownik widzi tylko „wylogowany".
    bookmaker="${2:-}"
    loginState="${3:-}"
    [[ -n "$bookmaker" ]] || { echo "BŁĄD: session wymaga sluga bukmachera (np. sts, superbet)." >&2; exit 2; }
    case "$loginState" in
      logged_in) loggedIn=true ;;
      logged_out) loggedIn=false ;;
      *) echo "BŁĄD: stan logowania to logged_in albo logged_out (otrzymano: '${loginState}')." >&2; exit 2 ;;
    esac
    body=$(printf '{"bookmaker":%s,"loggedIn":%s' "$(json_quote "$bookmaker")" "$loggedIn")
    [[ -n "${4:-}" ]] && body="$body,\"balance\":$4"
    [[ -n "${5:-}" ]] && body="$body,\"reason\":$(json_quote "$5")"
    [[ -n "${6:-}" ]] && body="$body,\"detail\":$(json_quote "$6")"
    body="$body}"
    api_curl_report -X POST -H "$(auth_header)" -H "Content-Type: application/json" \
      -d "$body" "$BASE/session"
    ;;
  help|*)
    cat <<'EOF'
lv-api.sh — API LasVegas dla egzekutora
  orders                          lista zleceń (poll)
  agent-config [meldunek]         model agenta z LasVegas (provider + model) — pyta o to cykl; meldunek = skill=…&os=…&creds=…&telegram=…
  attach <betId> <ticketId> <kurs> [stawka] [saldoPrzed] [saldoPo]   kupon wszedł, a „placed” dało 404 — dopnij dowód do zamkniętego zlecenia (nic nie stawia)
  session-policy                  czy po pracy wylogować się z buka (ustawienie z panelu bukmachera)
  login-state                     stan logowania buków + ile zleceń czeka (cykl: kto wymaga logowania)
  overlay <buk> <opis> [selektor] [tekstPrzycisku] [click|remove|escape]   zgłoś okno, które trzeba było zamknąć (rejestr wspólny)
  digest <sinceISO>               podsumowanie potwierdzeń tego urządzenia od chwili (linie na Telegram)
  session <bookmaker> <logged_in|logged_out> [balance] [reason] [detail]   stan logowania u buka (Krok 0; bramka: superbet, sts; reason z lv-login.py)
  verifications                   lista zleceń do weryfikacji (kupon mógł wejść bez potwierdzenia)
  verify <betId> <true|false> [ticketId] [detail]   rozstrzyga weryfikację (true = kupon na koncie)
  claim <betId>                   podbij zlecenie (QUEUED → PLACING)
  placed <betId> <ticketId> <odds> [stake] [balanceBefore] [balanceAfter]   raport postawienia (salda = bezpiecznik budżetu)
  failed <betId> <reason> [detail] [balanceBefore] [balanceAfter]   raport porażki (salda = dowód saldowy)
  skipped <betId> <reason> [detail]  świadome pominięcie (detail wymagany)
  kill-switch                     exit 0 = wolno, exit 1 = wstrzymane
  status                          stan reguł (JSON)
Env: LV_API_URL, LV_EXECUTOR_TOKEN (token wyłącznie ze środowiska — skrypt nie czyta plików z sekretami)
EOF
    ;;
esac
