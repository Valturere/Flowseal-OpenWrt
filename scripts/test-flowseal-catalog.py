"""Проверки каталога на локальных материалах официального релиза 2.0.0."""

import argparse
import copy
import io
import itertools
import json
import shlex
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

import flowseal_catalog as c
from flowseal_sources import (
    CORE_ARCHIVE_SHA, CORE_COMMIT, CORE_TAG, FLOWSEAL_200, FLOWSEAL_200_SHA, LISTS, LUAJIT_COMMIT,
    CatalogError, archive_files, normalized_lists, sha256,
)

FLOW_ASSET = "zapret-discord-youtube-2.0.0.tar.gz"
CORE_ASSET = "zapret2-v1.0.8-openwrt-embedded.tar.gz"


def assets(cache):
    source = lambda commit, path: (cache / f"{commit}-{Path(path).name}").read_bytes()
    flow_archive, core_archive = [(cache / name).read_bytes() for name in (FLOW_ASSET, CORE_ASSET)]
    if (sha256(flow_archive), sha256(core_archive)) != (FLOWSEAL_200_SHA, CORE_ARCHIVE_SHA):
        raise ValueError("Регрессионные тесты требуют оригинальных проверенных архивов")
    flow = {"repository": "Flowseal/zapret-discord-youtube", "tag": "2.0.0",
            "commit": FLOWSEAL_200, "sha256": FLOWSEAL_200_SHA, "archive": FLOW_ASSET}
    core = {"repository": "bol-van/zapret2", "tag": CORE_TAG,
            "commit": CORE_COMMIT, "sha256": CORE_ARCHIVE_SHA, "archive": CORE_ASSET}
    return (flow, core, archive_files(flow_archive, strip_root=True),
            archive_files(core_archive, strip_root=True),
            normalized_lists({target: source(FLOWSEAL_200, name) for name, target in LISTS.items()}),
            {"licenses/Flowseal-LICENSE.txt": source(FLOWSEAL_200, "LICENSE.txt"),
             "licenses/Zapret2-LICENSE.txt": source(CORE_COMMIT, "LICENSE.txt"),
             "licenses/LuaJIT-COPYRIGHT": source(LUAJIT_COMMIT, "COPYRIGHT")})


class FlowsealCatalogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sources = assets(cls.cache)
        cls.files = c.build(*cls.sources)
        cls.catalog = json.loads(cls.files["catalog.json"])

    def test_all_presets_and_option_order(self):
        expected = {"general", "general (EXP)", "general (ALT)", "general (SIMPLE FAKE)",
                    "general (SIMPLE FAKE ALT)", "general (SIMPLE FAKE ALT2)", "general (FAKE TLS AUTO)",
                    "general (FAKE TLS AUTO ALT)"}
        expected.update(f"general (ALT{i})" for i in range(2, 15))
        expected.update(f"general (FAKE TLS AUTO ALT{i})" for i in range(2, 5))
        self.assertEqual(expected, set(self.catalog["presets"]))
        significant = ("--new", "--lua-desync=", "--name=", "--template=", "--import=",
                       "--filter-l7=", "--payload=", "--in-range=", "--out-range=")
        for name, preset in self.catalog["presets"].items():
            with self.subTest(preset=name):
                args, _ = c.render(preset["argv_windows"], self.catalog["settings"], user_google=False)
                expected_order = [x for x in preset["argv_windows"] if x.startswith(significant)]
                self.assertEqual(expected_order, [x for x in args if x.startswith(significant)])
                self.assertEqual(args, shlex.split(c.args_file(args))[3:])

    def test_mode_matrix(self):
        observed = 0
        for name, preset in self.catalog["presets"].items():
            for ws, game, ipset in itertools.product(c.WS_MODES, c.GAME_MODES, c.IPSET_MODES):
                with self.subTest(preset=name, ws=ws, game=game, ipset=ipset):
                    argv, capture = c.render(preset["argv_windows"], self.catalog["settings"], ws=ws,
                                             game=game, ipset=ipset, game_tcp="5000-5005", game_udp="6000-6010")
                    tcp = "5000-5005" if game in ("all", "tcp") else "12"
                    udp = "6000-6010" if game in ("all", "udp") else "12"
                    self.assertTrue(capture["tcp"].endswith("," + tcp))
                    self.assertTrue(capture["udp"].endswith("," + udp))
                    self.assertIn(f"--filter-tcp={tcp}", argv)
                    self.assertIn(f"--filter-udp={udp}", argv)
                    self.assertFalse(any(x.startswith("--wf-") for x in argv))
                    ipfilename = {"loaded": "flowseal-ip4.txt", "none": "flowseal-ipset-none.txt",
                                  "any": "flowseal-ipset-any.txt"}[ipset]
                    self.assertIn(f"--ipset={c.BASE}/ipset/{ipfilename}", argv)
                    self.assertEqual(ws != "disabled", capture["tcp_empty_windows"])
                    self.assertEqual(ws != "disabled", "--name=GooglevideoWS" in argv)
                    self.assertEqual(ws == "ws-fake", any(x.startswith("--blob=gz:") for x in argv))
                    if ws != "disabled":
                        self.assertLess(argv.index("--name=GooglevideoWS"), argv.index("--lua-desync=wssize_compensate"))
                        self.assertTrue(any("wssize-compensate.lua" in x for x in argv))
                    observed += 1
        self.assertEqual(observed, 24 * 4 * 4 * 3)
        self.assertEqual(b"203.0.113.113/32\n", self.files["ipset/flowseal-ipset-none.txt"])
        self.assertEqual(b"", self.files["ipset/flowseal-ipset-any.txt"])

    def test_reject_damaged_or_unknown(self):
        flow, core, windows, target, lists, licenses = self.sources
        original = windows["general.bat"]
        faults = {
            "unknown option": original.replace(b"--filter-tcp=443", b"--unsupported=443", 1),
            "unknown variable": original.replace(b"%GameFilterTCP%", b"%UNTRUSTED%", 1),
            "unrelated command": original + b"\r\ncalc.exe\r\n",
            "unknown Lua parameter": original.replace(b":blob=ACTIVE_GAME", b":unsupported=ACTIVE_GAME", 1),
            "missing fake": None,
            "incompatible Lua ABI": None,
            "missing Lua": None,
        }
        for fault, bat in faults.items():
            with self.subTest(fault=fault):
                changed = windows.copy()
                if fault == "missing fake":
                    del changed["bin/ACTIVE_GAME_UDP.bin"]
                elif fault == "missing Lua":
                    del changed["lua/zapret-antidpi.lua"]
                elif fault == "incompatible Lua ABI":
                    changed["lua/zapret-lib.lua"] = changed["lua/zapret-lib.lua"].replace(
                        b"NFQWS2_COMPAT_VER_REQUIRED=6", b"NFQWS2_COMPAT_VER_REQUIRED=7", 1)
                else:
                    self.assertNotEqual(bat, original)
                    changed["general.bat"] = bat
                with self.assertRaises((CatalogError, KeyError)):
                    c.build(flow, core, changed, target, lists, licenses)

    def test_package_reproducibility_and_integrity(self):
        first = c.package(self.files)
        self.assertEqual(first, c.package(c.build(*self.sources)))
        self.assertEqual(1, sum(p.endswith("/nfqws2") for p in self.files))
        self.assertEqual(27, sum(p.startswith("bin/") and p.endswith(".bin") for p in self.files))
        with tarfile.open(fileobj=io.BytesIO(first), mode="r:gz") as archive:
            fake = [m for m in archive if m.name.startswith("bin/")]
        self.assertEqual(25, sum(m.isfile() for m in fake))
        self.assertEqual(2, sum(m.islnk() for m in fake))
        self.assertFalse(any(p.endswith((".exe", ".dll", ".bat", ".sys")) for p in self.files))
        self.assertTrue(set(self.catalog["external_files"]).isdisjoint(self.files))
        with tempfile.TemporaryDirectory() as work:
            path = Path(work) / "bundle.tar.gz"
            c.publish(path, first)
            c.publish(path, first)
            self.assertEqual(c.read_catalog(path), self.catalog)
            with self.assertRaises(CatalogError):
                c.publish(path, b"broken")
            self.assertEqual(path.read_bytes(), first)

    def test_compare_added_changed_removed(self):
        newer = copy.deepcopy(self.catalog)
        presets = newer["presets"]
        presets["general (NEW)"] = presets.pop("general (ALT)")
        presets["general"]["argv_windows"].append("--new")
        presets["general"]["sha256"] = "modified"
        delta = c.compare(self.catalog, newer)
        self.assertEqual(delta["added"], ["general (NEW)"])
        self.assertEqual(delta["changed"], ["general"])
        self.assertEqual(delta["removed"], ["general (ALT)"])
        self.assertEqual(delta["source_changed"], ["general"])

    def test_shell_syntax(self):
        if not self.shell:
            self.skipTest("На ПК отсутствует POSIX shell")
        for path, data in self.files.items():
            if path in c.CORE_RUNTIME or path in ("config", "init-user-lists"):
                with self.subTest(path=path):
                    run = subprocess.run([self.shell, "-n"], input=data, capture_output=True, timeout=5)
                    self.assertEqual(run.returncode, 0, run.stderr.decode(errors="replace"))

    def test_seed_user_files_without_overwriting(self):
        if not self.shell:
            self.skipTest("На ПК отсутствует POSIX shell")
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            (root / "ipset").mkdir()
            keep = root / self.catalog["external_files"][0]
            keep.write_bytes(b"my.example\n")
            (root / "init-user-lists").write_bytes(self.files["init-user-lists"])
            for _ in range(2):
                subprocess.run([self.shell, "./init-user-lists"], cwd=root, check=True, timeout=5)
                self.assertEqual(keep.read_bytes(), b"my.example\n")
                for path in self.catalog["external_files"][1:]:
                    self.assertEqual((root / path).read_bytes(), b"")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, required=True)
    parser.add_argument("--shell")
    options, remaining = parser.parse_known_args()
    FlowsealCatalogTests.cache = options.cache
    FlowsealCatalogTests.shell = options.shell
    unittest.main(argv=[__file__, *remaining])
