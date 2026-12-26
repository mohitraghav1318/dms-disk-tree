"""Run with: python3 -m unittest discover tests"""
import datetime as dt
import importlib.util
import os
import subprocess
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("disktree", os.path.join(HERE, "..", "disktree.py"))
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)
MB, GB = d.MB, d.GB


def fill(path, mb, age_days=0):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        for _ in range(mb):
            f.write(os.urandom(MB))
        f.flush()
        os.fsync(f.fileno())
    when = time.time() - age_days * d.DAY
    os.utime(path, (when, when))


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = os.path.realpath(self.tmp.name)
        self.old_home, d.HOME = d.HOME, self.home

    def tearDown(self):
        d.HOME = self.old_home
        self.tmp.cleanup()

    def scan(self):
        s = d.Scanner({os.lstat(self.home).st_dev})
        return s, s.walk(self.home)


class Measure(Base):
    def test_matches_du_with_hard_links_symlinks_and_sparse_files(self):
        fill(f"{self.home}/a/one.bin", 60)
        os.link(f"{self.home}/a/one.bin", f"{self.home}/a/two.bin")
        os.symlink("/usr", f"{self.home}/link")
        with open(f"{self.home}/sparse", "wb") as f:
            f.truncate(5 * GB)
        _, (size, _, _) = self.scan()
        du = int(subprocess.check_output(["du", "-xs", "--block-size=1", self.home]).split()[0])
        self.assertEqual(size, du)

    def test_small_folders_are_left_out(self):
        fill(f"{self.home}/big/x", 60)
        fill(f"{self.home}/small/x", 5)
        _, (_, _, node) = self.scan()
        self.assertEqual([os.path.basename(k["path"]) for k in node["kids"]], ["big"])


class Suggest(Base):
    def tips(self, min_mb=20, ignore=()):
        s, _ = self.scan()
        old, d.BROWSERS, apps, d.APPS = d.BROWSERS, [], d.APPS, []
        run, d.run = d.run, lambda cmd: ""
        try:
            return {t["name"]: t for t in d.suggest(s, min_mb * MB, list(ignore))}
        finally:
            d.BROWSERS, d.APPS, d.run = old, apps, run

    def test_cache_and_npm(self):
        fill(f"{self.home}/.cache/x", 30)
        fill(f"{self.home}/.npm/x", 30)
        t = self.tips()
        self.assertEqual(t[".cache"]["kind"], "del")
        self.assertEqual(t[".npm"]["command"], "npm cache clean --force")

    def test_node_modules_only_in_projects_left_alone(self):
        for name, age in (("old", 45), ("active", 1)):
            fill(f"{self.home}/{name}/package.json", 1, age)
            fill(f"{self.home}/{name}/node_modules/lib.js", 30, 0)
        t = self.tips()
        self.assertIn("node_modules in old", t)
        self.assertNotIn("node_modules in active", t)

    def test_folder_named_target_without_cargo_is_not_offered(self):
        fill(f"{self.home}/work/target/data.bin", 30, 400)
        self.assertNotIn("target in work", self.tips())

    def test_idle_folder_moves_but_code_projects_never_do(self):
        old, d.MB = d.MB, 1024  # so that 300 "MB" is small enough for a test
        try:
            fill_mb = 25
            for p in ("recordings/a.bin", "whisper/model.bin", "whisper/CMakeLists.txt", "app/.git/x", "app/assets/pic.bin"):
                os.makedirs(os.path.dirname(f"{self.home}/{p}"), exist_ok=True)
                with open(f"{self.home}/{p}", "wb") as f:
                    f.write(os.urandom(fill_mb * 1024 * 1024))
                when = time.time() - 200 * d.DAY
                os.utime(f"{self.home}/{p}", (when, when))
            t = self.tips()
        finally:
            d.MB = old
        self.assertEqual([n for n, x in t.items() if x["kind"] == "mov"], ["recordings"])

    def test_ignore_list(self):
        fill(f"{self.home}/.cache/x", 30)
        fill(f"{self.home}/Pictures/x", 30)
        self.assertEqual(self.tips(ignore=[f"{self.home}/Pictures", ".cache"]), {})

    def test_space_is_not_counted_twice(self):
        fill(f"{self.home}/Downloads/setup/x.bin", 30, 200)
        t = self.tips()
        self.assertEqual(list(t), ["Downloads"])


class Growth(unittest.TestCase):
    def result(self):
        return {"time": int(time.time()), "used": 30 * GB, "free": 90 * GB, "total": 120 * GB, "tips": [],
                "groups": [{"id": "home", "name": "Home", "icon": "home", "size": 5 * GB, "kids": [
                    {"path": "/h/code", "size": 3 * GB, "kids": []}, {"path": "/h/pics", "size": 1 * GB, "kids": []}]}]}

    def history(self, days):
        today = dt.date.today()
        return {(today - dt.timedelta(days=n)).isoformat():
                {"@used": 30 * GB - n * GB // 7, "@home": 5 * GB, "/h/code": 3 * GB - n * GB // 7, "/h/pics": 1 * GB}
                for n in days}

    def test_first_day_claims_no_growth(self):
        r = d.annotate(self.result(), self.history([0]), 7)
        self.assertIsNone(r["grow"])
        self.assertIsNone(r["fullDays"])
        self.assertIsNone(r["watch"])

    def test_forecast_waits_for_three_days(self):
        self.assertIsNone(d.annotate(self.result(), self.history([0, 2]), 7)["fullDays"])
        self.assertIsNotNone(d.annotate(self.result(), self.history([0, 3]), 7)["fullDays"])

    def test_seven_day_window(self):
        r = d.annotate(self.result(), self.history(range(0, 20)), 7)
        self.assertEqual(r["span"], 7)
        self.assertAlmostEqual(r["grow"] / GB, 1, places=3)
        self.assertAlmostEqual(r["fullDays"], 630, delta=1)
        self.assertEqual(r["watch"]["name"], "code")

    def test_gap_in_history_uses_the_day_before_the_window(self):
        self.assertEqual(d.annotate(self.result(), self.history([0, 1, 12]), 7)["span"], 12)

    def test_rest_row(self):
        r = d.annotate(self.result(), {}, 7)
        self.assertEqual(r["groups"][0]["kids"][-1]["name"], "Smaller items")


if __name__ == "__main__":
    unittest.main()
