"""Kafle wyszukiwarki w lv-place: wyrażenie JS, które czyta wyniki ze strony bukmachera.

Od 8.11.2026 do 7.12.2026 wyrażenie w `search_tiles` nie domykało nawiasu.
Przeglądarka odrzucała je jako SyntaxError, `js_val` połykał wyjątek, więc
wyszukiwarka STS i Superbetu zawsze widziała 0 kafli i kończyła się
`event_not_found`. Test puszcza to samo wyrażenie przez prawdziwy silnik JS
(node) ze stroną udaną przez `document.querySelectorAll`.

Uruchomienie:
    python3 -m unittest discover -s agent/lasvegas-skills-tap/tests -v
"""

from __future__ import annotations

import importlib.util
import json
import os
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "skills" / "lv-executor" / "scripts"

# Strona wyników: `querySelectorAll` oddaje kafle z `tiles`, zapisuje selektor.
FAKE_PAGE = r"""
const tiles = JSON.parse(process.argv[1]);
const seen = [];
const document = {
  querySelectorAll(selector) {
    seen.push(selector);
    return tiles.map((tile) => ({
      getAttribute: (name) => (name === "href" ? tile.href : null),
      innerText: tile.text,
    }));
  },
};
const value = eval(process.argv[2]);
process.stdout.write(JSON.stringify({ value, seen }));
"""


def harness_namespace() -> dict:
    """Funkcje programu harnessu (bez części `main`), jak w test_odds_gate."""
    spec = importlib.util.spec_from_file_location("lv_place_script_tiles", SCRIPTS / "lv-place.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    os.environ["LV_SKILL_DIR"] = str(SCRIPTS)
    os.environ["LV_PLACE_ORDER"] = json.dumps({"bookmaker": "sts"})
    try:
        head = module.HARNESS_PROGRAM.split("# ---------------- main ----------------")[0]
        namespace: dict = {}
        exec(compile(head, "<lv-place-harness-head>", "exec"), namespace)
    finally:
        os.environ.pop("LV_PLACE_ORDER", None)
    return namespace


class SearchTilesTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.node = shutil.which("node")
        if cls.node is None:
            raise AssertionError("brak node na PATH — ten test wykonuje wyrażenie JS w node")

    def run_on_page(self, tiles: list[dict], call):
        """Wywołuje `call(namespace)` z `js` wykonującym wyrażenie na udanej stronie."""
        namespace = harness_namespace()
        seen: list[str] = []

        def fake_js(expr):
            proc = subprocess.run(
                [self.node, "-e", FAKE_PAGE, json.dumps(tiles), expr],
                capture_output=True,
                text=True,
                timeout=20,
            )
            if proc.returncode != 0:
                # Tak jak przeglądarka: błąd wyrażenia to wyjątek, który js_val połyka.
                raise RuntimeError(proc.stderr.strip().splitlines()[-1:])
            out = json.loads(proc.stdout)
            seen.extend(out["seen"])
            return out["value"]

        namespace["js"] = fake_js
        return call(namespace), seen

    def test_sts_tiles_are_read_with_collapsed_whitespace(self):
        tiles = [
            {"href": "/kursy/pilka-nozna/barcelona-manchester-city", "text": "Barcelona\n  Manchester City\t1.95"},
            {"href": None, "text": None},
        ]
        result, seen = self.run_on_page(
            tiles, lambda ns: ns["search_tiles"](ns["STS_TILE_SELECTOR"], ns["STS_TILE_LIMIT"])
        )
        self.assertEqual(
            result,
            [
                {"href": "/kursy/pilka-nozna/barcelona-manchester-city", "text": "Barcelona Manchester City 1.95"},
                {"href": "", "text": ""},
            ],
        )
        self.assertEqual(seen, ['a[href*="/kursy/"]'])

    def test_limit_cuts_the_tile_list(self):
        tiles = [{"href": "/kursy/m-%d" % i, "text": "mecz %d" % i} for i in range(5)]
        result, _ = self.run_on_page(tiles, lambda ns: ns["search_tiles"]('a[href*="/kursy/"]', 3))
        self.assertEqual([tile["href"] for tile in result], ["/kursy/m-0", "/kursy/m-1", "/kursy/m-2"])

    def test_superbet_selector_with_quotes_reaches_the_page(self):
        selector = 'a.e2e-event-row, a[href*="/kursy/"]'
        result, seen = self.run_on_page(
            [{"href": "/kursy/x", "text": "x"}], lambda ns: ns["search_tiles"](selector, 80)
        )
        self.assertEqual(seen, [selector])
        self.assertEqual(result, [{"href": "/kursy/x", "text": "x"}])

    def test_sts_search_finds_the_ordered_match(self):
        # Wyniki dla „barcelona”: esport (odrzuca go sts_tile_ok), inny mecz Barcelony, właściwy kafel.
        tiles = [
            {"href": "/kursy/esport/barcelona-%28bjela%29", "text": "Esports Barcelona (Bjela)"},
            {"href": "/kursy/pilka-nozna/barcelona-atletico", "text": "Barcelona Atletico Madryt"},
            {"href": "/kursy/pilka-nozna/barcelona-manchester-city", "text": "Barcelona Manchester City"},
        ]
        href, _ = self.run_on_page(tiles, lambda ns: ns["sts_tile_href"]("Barcelona", "Manchester City"))
        self.assertEqual(href, "/kursy/pilka-nozna/barcelona-manchester-city")


if __name__ == "__main__":
    unittest.main()
