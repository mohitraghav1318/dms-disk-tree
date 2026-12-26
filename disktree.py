#!/usr/bin/env python3
"""Disk Tree scanner: measures folders, remembers sizes, suggests what to clean.

It only reads file sizes. It never deletes, moves or changes your files.

  disktree.py scan   measure the disk, save the result, print it as JSON
  disktree.py show   print the last saved result as JSON
"""
import argparse
import datetime as dt
import fcntl
import glob
import json
import os
import subprocess
import sys
import time

MB = 1024 * 1024
GB = 1024 * MB
SHOW_MIN = 50 * MB        # smaller folders are grouped as "Smaller folders"
REMEMBER_MIN = 20 * MB    # smaller folders are not kept in the history
BIG_FILE = 200 * MB       # single files at least this big get their own row
MAX_DEPTH = 6
KEEP_DAYS = 60
FORECAST_MIN_DAYS = 3
DAY = 86400

HOME = os.path.realpath(os.path.expanduser("~"))
STATE = os.path.join(
    os.environ.get("XDG_STATE_HOME") or os.path.join(HOME, ".local/state"), "dms-disk-tree")
LATEST = os.path.join(STATE, "latest.json")
HISTORY = os.path.join(STATE, "history.json")
NOTIFIED = os.path.join(STATE, "notified.json")

# Folders that tools rebuild, and a file beside them that proves it.
REBUILD = {
    "node_modules": (("package.json",), "Your package manager installs it again."),
    ".next": (("package.json",), "Next.js builds it again."),
    ".venv": (("requirements.txt", "pyproject.toml"), "Create it again from your requirements."),
    "venv": (("requirements.txt", "pyproject.toml"), "Create it again from your requirements."),
    "target": (("Cargo.toml",), "Cargo builds it again."),
}

# A folder holding one of these is a code project: moving it, or a part of it, can break things.
PROJECT_MARKS = {".git", "package.json", "pyproject.toml", "requirements.txt", "Cargo.toml", "go.mod",
                 "CMakeLists.txt", "Makefile", "manage.py"}

BROWSERS = [
    # name, install folder, settings folder, desktop file prefix, remove command
    ("Google Chrome", "/opt/google/chrome", ".config/google-chrome", "google-chrome",
     "sudo apt remove google-chrome-stable"),
    ("Brave", "/opt/brave.com/brave", ".config/BraveSoftware", "brave", "sudo apt remove brave-browser"),
    ("Microsoft Edge", "/opt/microsoft/msedge", ".config/microsoft-edge", "microsoft-edge",
     "sudo apt remove microsoft-edge-stable"),
    ("Vivaldi", "/opt/vivaldi", ".config/vivaldi", "vivaldi", "sudo apt remove vivaldi-stable"),
    ("Firefox", "/usr/lib/firefox", ".mozilla/firefox", "firefox", "sudo apt remove firefox"),
]

APPS = [
    # name, install folders, settings folder, remove command
    ("LibreOffice", ("/usr/lib/libreoffice", "/usr/share/libreoffice"), ".config/libreoffice",
     "sudo apt remove 'libreoffice*'"),
    ("Thunderbird", ("/usr/lib/thunderbird",), ".thunderbird", "sudo apt remove thunderbird"),
    ("Blender", ("/usr/share/blender",), ".config/blender", "sudo apt remove blender"),
    ("Discord", ("/usr/share/discord",), ".config/discord", "sudo apt remove discord"),
    ("Slack", ("/usr/lib/slack",), ".config/Slack", "sudo apt remove slack-desktop"),
    ("Zoom", ("/opt/zoom",), ".zoom", "sudo apt remove zoom"),
    ("VS Code", ("/usr/share/code",), ".config/Code", "sudo apt remove code"),
]


def load(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def save(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, separators=(",", ":"))
    os.replace(tmp, path)


def nice():
    """Stay out of the way of whatever the person is doing."""
    try:
        os.nice(19)
        subprocess.run(["ionice", "-c", "3", "-p", str(os.getpid())],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError:
        pass


# ---------------------------------------------------------------- measuring

class Scanner:
    """Adds up disk use the way `du -x` does: real blocks, hard links once,
    and never into another disk or partition."""

    def __init__(self, devices):
        self.devices = devices
        self.seen = set()
        self.sizes = {}       # path -> bytes, for folders worth remembering
        self.rebuildable = [] # (path, bytes, project folder, last edit of the project)
        self.idle = {}        # path -> newest edit, for folders worth remembering
        self.projects = set() # folders that hold code projects

    def file_size(self, st):
        if st.st_nlink > 1:
            key = (st.st_dev, st.st_ino)
            if key in self.seen:
                return 0
            self.seen.add(key)
        return st.st_blocks * 512

    def walk(self, path, depth=0, skip=()):
        """Returns (bytes, newest edit, node). node is None when it is too small to show."""
        total, newest, kids, held = 0, 0, [], []
        try:
            st = os.lstat(path)
            total += st.st_blocks * 512
            entries = list(os.scandir(path))
        except OSError:
            return total, newest, None
        names = {e.name for e in entries}
        if PROJECT_MARKS & names:
            self.projects.add(path)
        for e in entries:
            if e.path in skip:
                continue
            try:
                st = e.stat(follow_symlinks=False)
                is_dir = e.is_dir(follow_symlinks=False)
            except OSError:
                continue
            if st.st_dev not in self.devices:
                continue
            if not is_dir:
                size = self.file_size(st)
                total += size
                newest = max(newest, st.st_mtime)
                if size >= BIG_FILE:
                    kids.append({"path": e.path, "size": size, "file": True})
                    self.sizes[e.path] = size
                    self.idle[e.path] = st.st_mtime
                continue
            size, edited, node = self.walk(e.path, depth + 1, skip)
            total += size
            rule = REBUILD.get(e.name)
            if rule and names.intersection(rule[0]):
                # A rebuild is not a sign that someone works on the project.
                held.append((e.path, size))
            else:
                newest = max(newest, edited)
            if node:
                kids.append(node)
        for p, size in held:
            self.rebuildable.append((p, size, path, newest))
        if total >= REMEMBER_MIN:
            self.sizes[path] = total
            self.idle[path] = newest
        if total < SHOW_MIN or depth > MAX_DEPTH:
            return total, newest, None
        return total, newest, {"path": path, "size": total, "kids": kids}


def group(name, key, icon, nodes, size=None):
    return {"name": name, "id": key, "icon": icon, "kids": nodes,
            "size": sum(n["size"] for n in nodes) if size is None else size}


def swap_files():
    found = []
    try:
        with open("/proc/swaps") as f:
            for line in f.readlines()[1:]:
                part = line.split()
                if len(part) > 1 and part[1] == "file":
                    found.append(part[0])
    except OSError:
        pass
    found += [p for p in ("/swap.img", "/swapfile") if os.path.isfile(p)]
    return sorted(set(found))


def measure():
    devices = {os.lstat("/").st_dev, os.lstat(HOME).st_dev}
    scan = Scanner(devices)
    swaps = swap_files()
    snapd = "/var/lib/snapd"
    apart = {HOME, "/usr", "/opt", snapd, *swaps}

    def one(path):
        if not os.path.isdir(path) or os.path.islink(path):
            return 0, None
        size, _, node = scan.walk(path, 0, apart - {path})
        return size, node or {"path": path, "size": size, "kids": []}

    home_size, home = one(HOME)
    usr_size, usr = one("/usr")
    opt_size, opt = one("/opt")
    snap_size, snap = one(snapd)
    swap = []
    for p in swaps:
        try:
            swap.append({"path": p, "size": os.lstat(p).st_blocks * 512, "file": True})
        except OSError:
            pass
    other_size, _, other = scan.walk("/", 0, apart)

    used = free = total = 0
    for path in {os.lstat(p).st_dev: p for p in ("/", HOME)}.values():
        fs = os.statvfs(path)
        used += (fs.f_blocks - fs.f_bfree) * fs.f_frsize
        free += fs.f_bavail * fs.f_frsize
        total += fs.f_blocks * fs.f_frsize

    swap_size = sum(s["size"] for s in swap)
    known = home_size + usr_size + opt_size + snap_size + swap_size + other_size
    locked = max(0, used - known)
    other_kids = (other or {}).get("kids", [])
    if locked >= SHOW_MIN:
        other_kids = other_kids + [{"path": "", "size": locked, "name": "Locked files", "icon": "lock"}]
    groups = [
        group("Installed apps", "apps", "apps", [n for n in (usr, opt) if n]),
        group("Home", "home", "home", (home or {}).get("kids", []), home_size),
        group("Swap file", "swap", "lock", swap),
        group("Snap apps", "snap", "deployed_code", (snap or {}).get("kids", []), snap_size),
        group("Other system files", "other", "settings", other_kids, other_size + locked),
    ]
    for g in groups:
        scan.sizes["@" + g["id"]] = g["size"]
    # Free space is what is left after the part the system reserves.
    scan.sizes["@used"] = used
    return scan, {"time": int(time.time()), "used": used, "free": free, "total": total,
                  "groups": [g for g in groups if g["size"] > 0]}


# -------------------------------------------------------------- suggestions

def run(cmd):
    try:
        env = dict(os.environ, LC_ALL="C")
        return subprocess.run(cmd, capture_output=True, text=True, timeout=20, env=env).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def tidy(path):
    return "~" + path[len(HOME):] if path == HOME or path.startswith(HOME + "/") else path


def folder_size(path):
    """For folders too small to be remembered, or not walked on their own."""
    return Scanner({os.lstat(path).st_dev}).walk(path)[0] if os.path.isdir(path) else 0


def last_used(folder):
    """Newest change near the top of an app's settings folder, or 0 if never opened."""
    newest = 0
    for pattern in ("", "*", "*/*"):
        for p in glob.glob(os.path.join(HOME, folder, pattern)):
            try:
                newest = max(newest, os.lstat(p).st_mtime)
            except OSError:
                pass
    return newest


def ago(stamp):
    days = int((time.time() - stamp) / DAY)
    if days >= 60:
        return f"{days // 30} months"
    return f"{days} days"


def suggest(scan, min_size, ignore):
    size = scan.sizes.get
    now = time.time()
    tips = []

    def add(kind, name, path, amount, icon, note, why, action="open", command=""):
        if amount < min_size:
            return
        full = path or ""
        if any(i and (i == name.lower() or full == i or full.startswith(i.rstrip("/") + "/")) for i in ignore):
            return
        tips.append({"kind": kind, "name": name, "path": full, "size": amount, "icon": icon,
                     "note": note, "why": why, "action": action, "command": command})

    # Delete: things that come back by themselves.
    cache = os.path.join(HOME, ".cache")
    add("del", ".cache", cache, size(cache, 0), "mop", "Usually safe to clear",
        "Apps create these files again when they need them. Close your apps first.")
    trash = os.path.join(HOME, ".local/share/Trash")
    add("del", "Trash", trash, size(trash, 0), "delete", "Files you already deleted",
        "They still use space until you empty the Trash.")
    apt = "/var/cache/apt"
    add("del", "Ubuntu installer files", apt, size(apt, 0), "deployed_code", "Left over from installs and updates",
        "The apps are already installed, so these downloads are spare.", "copy", "sudo apt clean")
    npm = os.path.join(HOME, ".npm")
    add("del", ".npm", npm, size(npm, 0), "code", "Package download cache",
        "npm downloads packages again when a project needs them.", "copy", "npm cache clean --force")
    bun = os.path.join(HOME, ".bun/install/cache")
    add("del", "Bun cache", bun, size(bun, 0), "code", "Package download cache",
        "Bun downloads packages again when a project needs them.", "copy", "bun pm cache rm")
    logs = "/var/log/journal"
    if size(logs, 0) >= 500 * MB:
        add("del", "System logs", logs, size(logs) - 200 * MB, "description", "Old system messages",
            "This keeps the newest 200 MB and clears the rest.", "copy", "sudo journalctl --vacuum-size=200M")
    for path, amount, project, edited in sorted(scan.rebuildable, key=lambda r: -r[1])[:40]:
        inside_known = any(path.startswith(p + "/") for p in (cache, trash, npm, bun)) or "/node_modules/" in path
        if inside_known or not path.startswith(HOME + "/") or not edited or now - edited < 30 * DAY:
            continue
        base = os.path.basename(path)
        add("del", f"{base} in {os.path.basename(project)}", path, amount, "code",
            f"Project not edited for {ago(edited)}", REBUILD[base][1] + " Your own code stays.")

    # Remove: apps you may not need.
    old = 0
    names = []
    for line in run(["snap", "list", "--all"]).splitlines():
        if line.rstrip().endswith("disabled") or ",disabled" in line:
            part = line.split()
            snap_file = f"/var/lib/snapd/snaps/{part[0]}_{part[2]}.snap"
            try:
                old += os.lstat(snap_file).st_blocks * 512
                names.append(f"sudo snap remove {part[0]} --revision={part[2]}")
            except OSError:
                pass
    add("rem", "Older snap versions", "", old, "history", "Kept in case an update goes wrong",
        "The current versions stay installed.", "copy", " && ".join(names))
    here = [b for b in BROWSERS if os.path.isdir(b[1])]
    if len(here) > 1:
        default = run(["xdg-settings", "get", "default-web-browser"]).strip()
        spare = [b for b in here if not default.startswith(b[3])] if default else here
        if spare:
            b = min(spare, key=lambda x: last_used(x[2]))
            keep = next((x[0] for x in here if default and default.startswith(x[3])),
                        next(x[0] for x in here if x is not b))
            add("rem", b[0], b[1], size(b[1], 0), "language", f"You also have {keep}",
                "Remove it only if you don't need both browsers.", "copy", b[4])
    for name, folders, settings, command in APPS:
        amount = sum(size(f, 0) for f in folders)
        if not amount:
            continue
        used = last_used(settings)
        if used and now - used < 60 * DAY:
            continue
        note = f"Not used for {ago(used)}" if used else "It looks like you never opened it"
        add("rem", name, folders[0], amount, "apps", note, "You can install it again at any time.", "copy", command)

    # Move: worth keeping, but not needed on this disk.
    for name, icon in (("Pictures", "image"), ("Videos", "movie"), ("Music", "music_note"), ("Downloads", "download")):
        path = os.path.join(HOME, name)
        why = ("Move what you want to keep and delete the rest." if name == "Downloads"
               else "Copy it to the SSD and check the copy before you delete anything here.")
        add("mov", name, path, size(path, 0), icon, "Worth keeping, but it can live elsewhere"
            if name != "Downloads" else "Often holds files you no longer need", why)
    for path, amount in sorted(scan.sizes.items(), key=lambda kv: (kv[0].count("/"), -kv[1])):
        rel = path[len(HOME) + 1:] if path.startswith(HOME + "/") else ""
        if not rel or rel.startswith(".") or "/." in rel or "node_modules" in rel or rel == "snap" or rel.startswith("snap/"):
            continue
        if any(path == p or path.startswith(p + "/") or p.startswith(path + "/") for p in scan.projects if p != HOME):
            continue
        edited = scan.idle.get(path, 0)
        if amount < max(min_size, 300 * MB) or not edited or now - edited < 90 * DAY:
            continue
        is_file = os.path.isfile(path)
        add("mov", os.path.basename(path), path, amount, "draft" if is_file else "folder",
            f"Nothing changed for {ago(edited)}", "Copy it to the SSD and check the copy before you delete it here.")

    # Never count the same space twice.
    kept = []
    for t in tips:
        if t["path"] and any(k["path"] and (t["path"] == k["path"] or t["path"].startswith(k["path"] + "/")
                                           or k["path"].startswith(t["path"] + "/")) for k in kept):
            continue
        kept.append(t)
    return sorted(kept, key=lambda t: -t["size"])


# ------------------------------------------------------------------- growth

def day_name(stamp):
    return dt.date.fromtimestamp(stamp).isoformat()


def pick_baseline(history, today, window):
    """The day to compare with: `window` days ago, or the oldest one we have."""
    limit = (dt.date.fromisoformat(today) - dt.timedelta(days=window)).isoformat()
    past = sorted(d for d in history if d < today)
    if not past:
        return None
    before = [d for d in past if d <= limit]
    return before[-1] if before else past[0]


def annotate(result, history, window):
    today = day_name(result["time"])
    now_sizes = history.get(today, {})
    base_day = pick_baseline(history, today, window)
    base = history.get(base_day) if base_day else None
    days = sorted(d for d in history if base_day and base_day <= d <= today)

    def growth(key):
        if base is None:
            return None
        return now_sizes.get(key, 0) - base.get(key, 0)

    def spark(key):
        if len(days) < 2:
            return []
        step = max(1, len(days) // 12)
        picked = days[::step]
        if picked[-1] != days[-1]:
            picked.append(days[-1])
        return [history[d].get(key, 0) for d in picked]

    def dress(node):
        node["name"] = node.get("name") or os.path.basename(node["path"])
        node["grow"] = growth(node["path"]) if node["path"] else None
        kids = sorted(node.get("kids", []), key=lambda n: -n["size"])
        for k in kids:
            dress(k)
        rest = node["size"] - sum(k["size"] for k in kids)
        if kids and rest >= 10 * MB:
            kids.append({"path": "", "name": "Smaller items", "size": rest, "grow": None,
                         "kids": [], "icon": "more_horiz"})
        node["kids"] = kids

    for g in result["groups"]:
        key = "@" + g["id"]
        g["path"] = HOME if g["id"] == "home" else ""
        dress(g)
        g["grow"] = growth(key)
    result["groups"].sort(key=lambda g: -g["size"])
    for t in result["tips"]:
        t["grow"] = growth(t["path"]) if t["path"] else None
        t["spark"] = spark(t["path"]) if t["path"] else []

    result["window"] = window
    result["span"] = 0
    result["grow"] = result["fullDays"] = result["watch"] = None
    if base is not None:
        span = (dt.date.fromisoformat(today) - dt.date.fromisoformat(base_day)).days
        result["span"] = span
        result["grow"] = growth("@used")
        if span >= FORECAST_MIN_DAYS and result["grow"] > 0:
            result["fullDays"] = round(result["free"] / (result["grow"] / span))
        top = [k for g in result["groups"] if g["id"] == "home" for k in g["kids"] if k["path"]]
        top += [dict(g, path="@snap") for g in result["groups"] if g["id"] == "snap"]
        top = [k for k in top if (k["grow"] or 0) >= 50 * MB]
        if top:
            best = max(top, key=lambda k: k["grow"])
            result["watch"] = {"name": best["name"], "size": best["size"], "grow": best["grow"],
                               "path": "" if best["path"] == "@snap" else best["path"],
                               "spark": spark(best["path"])}
    return result


def warn(result, limit_gb):
    """One desktop notification per folder per week, when it grows past the limit."""
    if limit_gb <= 0 or not result.get("watch"):
        return
    w = result["watch"]
    if w["grow"] < limit_gb * GB:
        return
    told = load(NOTIFIED, {})
    if time.time() - told.get(w["name"], 0) < 7 * DAY:
        return
    period = "1 day" if result["span"] == 1 else f"{result['span']} days"
    try:
        subprocess.run(["notify-send", "-a", "Disk Tree", "-i", "drive-harddisk", f"{w['name']} is growing fast",
                        f"It grew {w['grow'] / GB:.1f} GB in {period} and now uses {w['size'] / GB:.1f} GB."],
                       timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return
    told[w["name"]] = int(time.time())
    save(NOTIFIED, told)


# --------------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser(description="Disk Tree scanner. Only reads sizes; never changes your files.")
    ap.add_argument("command", choices=["scan", "show"])
    ap.add_argument("--window", type=int, default=7, help="compare with this many days ago (default 7)")
    ap.add_argument("--min-mb", type=int, default=200, help="smallest suggestion in MB (default 200)")
    ap.add_argument("--warn-gb", type=float, default=0, help="notify when a folder grows more than this (0 = off)")
    ap.add_argument("--ignore", default="", help="folders or names to never suggest, separated by commas")
    a = ap.parse_args()

    if a.command == "scan":
        os.makedirs(STATE, mode=0o700, exist_ok=True)
        started = time.time()
        with open(os.path.join(STATE, "lock"), "w") as lock:
            # With two monitors there can be two widgets: the second one waits and reuses the scan.
            fcntl.flock(lock, fcntl.LOCK_EX)
            if load(LATEST, {}).get("time", 0) < int(started):
                nice()
                scan, result = measure()
                ignore = [os.path.expanduser(i.strip()) for i in a.ignore.split(",") if i.strip()]
                ignore = [i if i.startswith("/") else i.lower() for i in ignore]
                result["tips"] = suggest(scan, a.min_mb * MB, ignore)
                history = load(HISTORY, {})
                history[day_name(result["time"])] = {k: v for k, v in scan.sizes.items()}
                oldest = (dt.date.today() - dt.timedelta(days=KEEP_DAYS)).isoformat()
                save(HISTORY, {d: s for d, s in history.items() if d >= oldest})
                save(LATEST, result)
                warn(annotate(load(LATEST, {}), load(HISTORY, {}), a.window), a.warn_gb)
    result = load(LATEST, None)
    if not result:
        print("{}")
        return 0
    result = annotate(result, load(HISTORY, {}), a.window)
    json.dump(result, sys.stdout, separators=(",", ":"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
