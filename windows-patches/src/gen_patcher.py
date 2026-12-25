# -*- coding: utf-8 -*-
"""Generate patcher.py for TwinDeskPatchSetup: embeds the four verified
patches (from/to) as base64 so the built exe is byte-exact, quoting-free
and idempotent. Run from anywhere; paths are absolute."""
import base64
import pathlib

WS = pathlib.Path(r"C:/Users/mingh/WorkBuddy/2026-12-03-00-28-56")

# --- Patch 1/2: windows/ui-phone.js + windows/mesh/ui-phone.js (fix #30, 2026-12-11)
p1_from = "      showBtn.disabled = !ready;"
p1_to = ("      showBtn.disabled = !(ready || br.nativeMirror); "
         "// native mirror: the phone shares its screen itself "
         "- no wireless debugging needed (same as iOS)")

# --- Patch 3: shared/ui-device-android.js ("Show screen" button, fix #30, 2026-12-12)
p3_pairs = [
    ("showBtn.disabled = !ready;",
     "showBtn.disabled = !(ready || br.nativeMirror); // native mirror: the phone shares its screen itself (phone.info caps), no wireless debugging needed"),
    ("showBtn.title = ready ? '' :",
     "showBtn.title = (ready || br.nativeMirror) ? '' :"),
    ("state: ready ? devName : t('Needs wireless debugging (Connection)'), run: () => ready && api.phoneScreen(true)",
     "state: (ready || br.nativeMirror) ? devName : t('Needs wireless debugging (Connection)'), run: () => (ready || br.nativeMirror) && api.phoneScreen(true)"),
]

# --- Patch 4: windows/phoneview.js openScreen zombie check (2026-12-14; re-extracted for 3.4.1)
# Extract byte-exact blocks from the workspace original / patched files.
# 3.4.1: upstream refactored openScreen's first return to this._showWin(open.win);
# the zombie bug itself is NOT fixed upstream, so this patch still applies.
po = (WS / "phoneview.js.orig-3.4.1").read_text(encoding="utf-8")
pp = (WS / "phoneview.js.patched-3.4.1").read_text(encoding="utf-8")
key = "  openScreen() {"
tail = "if (open) return this._showWin(open.win);"


def block(src):
    i = src.index(key)
    j = src.index(tail, i)
    j = src.index("\n", j)  # include the trailing newline? no - stop before it
    return src[i:j]


p4_from = block(po)
p4_to = block(pp)
assert "zombie" in p4_to and "zombie" not in p4_from

B = lambda s: base64.b64encode(s.encode("utf-8")).decode("ascii")

pairs3 = [(B(f), B(t)) for f, t in p3_pairs]

TEMPLATE = '''# -*- coding: utf-8 -*-
"""TwinDeskPatchSetup - applies all TwinDesk 3.4.1 local patches in one shot.

Patches (all idempotent, marker-checked, original backed up once):
  1. windows/ui-phone.js          - "Show Phone Screen" button works via native mirror
  2. windows/mesh/ui-phone.js     - same, mesh UI
  3. shared/ui-device-android.js  - "Show screen" hero/tile button works via native mirror
  4. windows/phoneview.js         - openScreen() zombie-window check (2026-12-14)

Auto-elevates via the requireAdministrator manifest (UAC on double-click).
Stdlib only. Log: %LOCALAPPDATA%/TwinDeskPatchSetup.log
"""
import base64
import ctypes
import os
import shutil
import subprocess
import time
from datetime import datetime

ROOT = r"C:\\Program Files\\TwinDesk"
APP = os.path.join(ROOT, "resources", "app")
LOG = os.path.join(os.environ.get("LOCALAPPDATA", r"C:\\Windows\\Temp"),
                   "TwinDeskPatchSetup.log")

P1_FROM = "{p1f}"
P1_TO = "{p1t}"
P3_PAIRS = [
{p3lines}
]
P4_FROM = "{p4f}"
P4_TO = "{p4t}"

PATCHES = [
    ("windows\\\\ui-phone.js", "br.nativeMirror", [(P1_FROM, P1_TO)]),
    ("windows\\\\mesh\\\\ui-phone.js", "br.nativeMirror", [(P1_FROM, P1_TO)]),
    ("shared\\\\ui-device-android.js", "br.nativeMirror", P3_PAIRS),
    ("windows\\\\phoneview.js", "zombie", [(P4_FROM, P4_TO)]),
]


def log(msg):
    line = datetime.now().strftime("%Y-%m-%d %H:%M:%S") + "  " + msg
    try:
        print(line)
    except Exception:
        pass
    try:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(line + "\\n")
    except OSError:
        pass


def dec(b64):
    return base64.b64decode(b64).decode("utf-8")


def apply_all():
    """Return (results, changed). results: list of (status, relpath, detail)."""
    results = []
    changed = 0
    if not os.path.isdir(APP):
        results.append(("ERROR", APP, "install dir not found - is TwinDesk 3.4.1 installed here?"))
        return results, changed
    for rel, marker, pairs in PATCHES:
        path = os.path.join(APP, rel)
        if not os.path.isfile(path):
            results.append(("MISSING", rel, ""))
            continue
        with open(path, "r", encoding="utf-8", newline="") as f:
            s = f.read()
        if marker in s:
            results.append(("ALREADY", rel, ""))
            continue
        ns = s
        ok = True
        for frm_b64, to_b64 in pairs:
            frm, to = dec(frm_b64), dec(to_b64)
            n = ns.count(frm)
            if n != 1:
                ok = False
                log("FAIL %s: pattern found %d times (expected 1): %s..."
                    % (rel, n, frm[:60]))
                continue
            ns = ns.replace(frm, to)
            log("replaced in %s: %s..." % (rel, frm[:60]))
        if not ok:
            results.append(("PATTERN_MISMATCH", rel, "file changed since patch was made - NOT written"))
            continue
        bak = path + ".premirror.bak"
        if not os.path.isfile(bak):
            shutil.copy2(path, bak)
            log("backup -> " + bak)
        with open(path, "w", encoding="utf-8", newline="") as f:
            f.write(ns)
        with open(path, "r", encoding="utf-8", newline="") as f:
            s2 = f.read()
        if marker in s2:
            results.append(("PATCHED", rel, ""))
            changed += 1
            log("patched OK: " + rel)
        else:
            results.append(("VERIFY_FAIL", rel, "marker missing after write"))
            log("VERIFY FAIL: " + rel)
    return results, changed


HEADLESS = os.environ.get("TD_PATCHER_HEADLESS") == "1"


def msgbox(text, title, kind=0):
    if HEADLESS:
        log("HEADLESS msgbox: " + title + " | " + text.replace("\\n", " / ")[:200])
        return 0
    try:
        ctypes.windll.user32.MessageBoxW(0, text, title, kind)
    except OSError:
        pass


def restart_twindesk():
    subprocess.run(["taskkill", "/F", "/IM", "TwinDesk.exe"],
                   capture_output=True)
    time.sleep(2)
    exe = os.path.join(ROOT, "TwinDesk.exe")
    if os.path.isfile(exe):
        subprocess.Popen([exe])
        log("TwinDesk restarted")


def main():
    results, changed = apply_all()
    bad = [r for r in results if r[0] in ("ERROR", "MISSING", "PATTERN_MISMATCH", "VERIFY_FAIL")]
    lines = []
    for status, rel, detail in results:
        lines.append("%-16s %s %s" % (status, rel, detail))
    summary = "\\n".join(lines)
    log("---- summary ----\\n" + summary)
    if bad:
        msgbox("Some patches could NOT be applied:\\n\\n" + summary +
               "\\n\\nNothing broken - see " + LOG + " for details.",
               "TwinDesk Patch Setup", 0x10)
        return 1
    if changed == 0:
        msgbox("All patches are already in place - nothing to do.\\n\\n" + summary,
               "TwinDesk Patch Setup", 0x40)
        return 0
    if HEADLESS:
        ask = 7  # headless test never restarts
    else:
        try:
            ask = ctypes.windll.user32.MessageBoxW(
                0, "Patches applied:\\n\\n" + summary +
                "\\n\\nRestart TwinDesk now so the fixes take effect?",
                "TwinDesk Patch Setup", 0x24)  # Yes/No + question icon
        except OSError:
            ask = 6  # Yes
    if ask == 6:  # IDYES
        restart_twindesk()
    else:
        log("user declined restart - patches on disk, take effect on next start")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
'''

p3lines = ",\n".join('    ("%s", "%s")' % (a, b) for a, b in pairs3)
out = TEMPLATE.format(p1f=B(p1_from), p1t=B(p1_to), p3lines=p3lines,
                      p4f=B(p4_from), p4t=B(p4_to))
dest = WS / "td-patcher-src" / "patcher.py"
dest.write_text(out, encoding="utf-8")
print("wrote", dest, len(out), "bytes")
print("p4_from lines:", p4_from.count("\n") + 1, "| p4_to lines:", p4_to.count("\n") + 1)