"""Testy strażników w lv-place.py i lv-login.py bez przeglądarki.

Sprawdzają kluczowe reguły bezpieczeństwa i regresje z produkcji:
- blokada `insufficient_balance` w `prepare` przed kliknięciem i bez budzenia LLM,
- parsowanie kursu z 1 cyfrą po przecinku i spacjami tysięcznymi,
- brak fałszywego `odds_drift` przy nieczytelnym DOM w `sts_commit` / `sts_commit_ako`,
- zachowanie zaakceptowanego kursu po dialogu zmiany kursu (`actualOdds`),
- akceptacja HTTP 201 Created w `sts_ticket_from_network`,
- respektowanie wygasłego `users:sessionExpire` w `sb_logged_in` i `lv-login.py`,
- fallback na `button.odd-button` w `sb_find_odd` (zgodnie z playbookiem Superbet).
"""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "skills" / "lv-executor" / "scripts"


def load_place_namespace(order: dict, stubs: dict | None = None) -> dict:
    spec = importlib.util.spec_from_file_location("lv_place_guards_mod", SCRIPTS / "lv-place.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    os.environ["LV_SKILL_DIR"] = str(SCRIPTS)
    os.environ["LV_PLACE_ORDER"] = json.dumps(order)
    os.environ.pop("LV_PLACE_SKIP_LOGIN", None)
    try:
        head = module.HARNESS_PROGRAM.split("# ---------------- main ----------------")[0]
        ns: dict = {
            "js": lambda _expr: None,
            "cdp": lambda *_a, **_kw: {},
            "drain_events": lambda: [],
            "capture_screenshot": lambda _path: None,
            "goto_url": lambda _url: None,
            "wait_for_load": lambda _t=20: None,
            "new_tab": lambda _url: None,
            "press_key": lambda _key: None,
            "type_text": lambda _text: None,
            "fill_input": lambda _sel, _val: None,
        }
        exec(compile(head, "<lv-place-guards>", "exec"), ns)
        if stubs:
            ns.update(stubs)
        return ns
    finally:
        os.environ.pop("LV_PLACE_ORDER", None)


class LvPlaceGuardsTest(unittest.TestCase):
    def test_sts_prepare_skips_when_balance_below_stake(self):
        ns = load_place_namespace(
            {
                "betId": "b-1",
                "bookmaker": "sts",
                "homeTeam": "Legia Warszawa",
                "awayTeam": "Lech Poznań",
                "market": "1x2",
                "outcome": "home",
                "odds": 2.0,
                "stake": 28.67,
            },
            {
                "sts_desktop_viewport": lambda: None,
                "sts_open_event": lambda *_a, **_kw: None,
                "sts_logged_in": lambda: True,
                "sts_balance": lambda: 16.50,
            },
        )
        res = ns["sts_prepare"]()
        self.assertEqual(res["state"], "skipped")
        self.assertEqual(res["reason"], "insufficient_balance")
        self.assertEqual(res["balanceBefore"], 16.50)

    def test_sb_prepare_skips_when_balance_below_stake(self):
        ns = load_place_namespace(
            {
                "betId": "b-2",
                "bookmaker": "superbet",
                "homeTeam": "Lech Poznań",
                "awayTeam": "Zagłębie Lubin",
                "market": "corners_ou115",
                "outcome": "corners_under",
                "odds": 1.64,
                "stake": 28.67,
            },
            {
                "sb_desktop_viewport": lambda: None,
                "sb_open_event": lambda *_a, **_kw: None,
                "sb_logged_in": lambda: True,
                "sb_balance": lambda: 16.50,
            },
        )
        res = ns["sb_prepare"]()
        self.assertEqual(res["state"], "skipped")
        self.assertEqual(res["reason"], "insufficient_balance")
        self.assertEqual(res["balanceBefore"], 16.50)

    def test_parse_odds_accepts_one_decimal_and_thousands_spaces(self):
        ns = load_place_namespace({"betId": "b-3", "bookmaker": "sts"})
        parse_odds = ns["parse_odds"]
        self.assertEqual(parse_odds("1.8"), 1.8)
        self.assertEqual(parse_odds("1 015,5"), 1015.5)
        self.assertEqual(parse_odds("1\u00a0015,54"), 1015.54)
        self.assertEqual(parse_odds("1000"), 1000.0)

    def test_sts_commit_falls_back_to_total_odds_and_never_aborts_with_none_odds_drift(self):
        ns = load_place_namespace(
            {
                "betId": "b-4",
                "bookmaker": "sts",
                "homeTeam": "Legia",
                "awayTeam": "Lech",
                "market": "1x2",
                "outcome": "home",
                "odds": 2.0,
                "stake": 10.0,
            },
            {
                "sts_desktop_viewport": lambda: None,
                "sts_logged_in": lambda: True,
                "js_bool": lambda _expr: True,
                "js_str": lambda _expr: "",
                "sts_slip_matches": lambda _label: True,
                "sts_total_odds": lambda: None,
            },
        )
        res = ns["sts_commit"]()
        self.assertEqual(res["state"], "needs_model")
        self.assertEqual(res["reason"], "odds_unreadable")

    def test_sts_commit_ako_returns_retryable_page_error_when_total_odds_unreadable(self):
        ns = load_place_namespace(
            {
                "betId": "b-5",
                "bookmaker": "sts",
                "odds": 100.5,
                "stake": 10.0,
                "legs": [
                    {"eventId": "e1", "homeTeam": "A", "awayTeam": "B", "market": "1x2", "outcome": "home", "odds": 10.0},
                    {"eventId": "e2", "homeTeam": "C", "awayTeam": "D", "market": "1x2", "outcome": "home", "odds": 10.05},
                ],
            },
            {
                "sts_desktop_viewport": lambda: None,
                "sts_logged_in": lambda: True,
                "js_bool": lambda _expr: True,
                "sts_slip_legs": lambda: 2,
                "sts_slip_has_leg": lambda _h, _a: True,
                "sts_total_odds": lambda: None,
                "sts_clear_slip": lambda: True,
            },
        )
        res = ns["sts_commit_ako"]()
        self.assertEqual(res["state"], "failed")
        self.assertEqual(res["reason"], "page_error")

    def test_sts_commit_preserves_accepted_odds_from_place_dialog(self):
        ns = load_place_namespace(
            {
                "betId": "b-6",
                "bookmaker": "sts",
                "odds": 2.0,
                "stake": 10.0,
            },
            {
                "sts_desktop_viewport": lambda: None,
                "sts_logged_in": lambda: True,
                "js_bool": lambda _expr: True,
                "js_str": lambda _expr: "1 2.00",
                "sts_slip_matches": lambda _label: True,
                "sts_place": lambda: {"state": "placed", "actualOdds": 1.98, "ticketId": "123456789012345678"},
            },
        )
        res = ns["sts_commit"]()
        self.assertEqual(res["state"], "placed")
        self.assertEqual(res["actualOdds"], 1.98)

    def test_sts_ticket_from_network_accepts_201_created(self):
        ns = load_place_namespace(
            {"betId": "b-7", "bookmaker": "sts"},
            {
                "drain_events": lambda: [
                    {
                        "method": "Network.responseReceived",
                        "params": {
                            "requestId": "req-1",
                            "response": {
                                "url": "https://api.sts.pl/betslip/coupon",
                                "status": 201,
                            },
                        },
                    }
                ],
                "cdp": lambda method, **_kw: (
                    {"body": '{"couponId":"571026110015833880"}'}
                    if method == "Network.getResponseBody"
                    else {}
                ),
            },
        )
        self.assertEqual(ns["sts_ticket_from_network"](), "571026110015833880")

    def test_superbet_session_expire_overrides_stale_localstorage_user(self):
        spec = importlib.util.spec_from_file_location("lv_login_mod", SCRIPTS / "lv-login.py")
        login_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(login_mod)
        # Wyciągamy wyrażenie JS SB_LOGGED i odpalamy je w Node z wygasłym sessionExpire.
        login_ns: dict = {}
        head = login_mod.HARNESS_PROGRAM.split("try:\n    ensure_real_tab()")[0]
        exec(compile(head, "<lv-login-head>", "exec"), login_ns)
        sb_expr = login_ns["SB_LOGGED"]
        node_code = (
            "const store = {"
            " user: JSON.stringify({ value: { id: 1 } }),"
            " 'users:sessionExpire': JSON.stringify({ value: Date.now() - 60000 })"
            "};"
            "globalThis.localStorage = { getItem: (k) => store[k] ?? null };"
            f"console.log(Boolean({sb_expr}));"
        )
        proc = subprocess.run(["node", "-e", node_code], capture_output=True, text=True, check=True)
        self.assertEqual(proc.stdout.strip(), "false")

    def test_sb_find_odd_has_odd_button_fallback(self):
        text = (SCRIPTS / "lv-place.py").read_text(encoding="utf-8")
        self.assertIn("button.odd-button", text)

    def test_sts_tile_ok_rejects_non_football_sports_and_accepts_football(self):
        ns = load_place_namespace({"betId": "b-8", "bookmaker": "sts"})
        sts_tile_ok = ns["sts_tile_ok"]
        norm = ns["norm"]
        for href, raw_text in [
            ("/kursy/pilka-reczna/barcelona-psg/h123", "Piłka ręczna, Liga Mistrzów Barcelona - PSG"),
            ("/kursy/barcelona-psg/h123", "Piłka ręczna Europa Liga Mistrzów Barcelona - PSG"),
            ("/kursy/koszykowka/real-madryt-barcelona/b123", "Koszykówka Euroliga Real Madryt - Barcelona"),
            ("/kursy/siatkowka/jastrzebski-resovia/v1", "Siatkówka PlusLiga Jastrzębski - Resovia"),
            ("/kursy/hokej/gks-tychy-cracovia/h1", "Hokej na lodzie GKS Tychy - Cracovia"),
            ("/kursy/futsal/barcelona-benfica/f1", "Futsal Liga Mistrzów Barcelona - Benfica"),
            ("/kursy/esport/dortmund-%28bjela%29", "Esports B Dortmund (Bjela)"),
        ]:
            text = norm(raw_text + " " + href.replace("-", " "))
            self.assertFalse(sts_tile_ok(href, text), f"Powinno odrzucić nie-piłkarski kafel: {href} / {raw_text}")

        for href, raw_text in [
            ("/kursy/aston-villa-psg/f3456789", "Europa, Liga Mistrzów Aston Villa - PSG"),
            ("/kursy/slovan-bratyslawa-szachtar-donieck/f3456790", "Slovan Bratysława - Szachtar Donieck"),
            ("/kursy/darmstadt-wolfsburg/f1234567", "Niemcy, Puchar Darmstadt - Wolfsburg"),
        ]:
            text = norm(raw_text + " " + href.replace("-", " "))
            self.assertTrue(sts_tile_ok(href, text), f"Powinno zaakceptować piłkarski kafel: {href} / {raw_text}")

    def test_sts_tile_href_picks_football_psg_over_handball_psg(self):
        ns = load_place_namespace({"betId": "b-9", "bookmaker": "sts"})
        tiles = [
            {"href": "/kursy/barcelona-psg/h999", "text": "Piłka ręczna, Liga Mistrzów Barcelona - PSG"},
            {"href": "/kursy/barcelona-psg/f111", "text": "Europa, Liga Mistrzów Barcelona - PSG"},
        ]
        href = ns["sts_tile_href"]("FC Barcelona", "Paris Saint Germain", tiles=tiles)
        self.assertEqual(href, "/kursy/barcelona-psg/f111")


if __name__ == "__main__":
    unittest.main()
