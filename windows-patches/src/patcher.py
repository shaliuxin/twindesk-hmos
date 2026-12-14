# -*- coding: utf-8 -*-
"""TwinDeskPatchSetup - applies all TwinDesk 3.3.4 local patches in one shot.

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

ROOT = r"C:\Program Files\TwinDesk"
APP = os.path.join(ROOT, "resources", "app")
LOG = os.path.join(os.environ.get("LOCALAPPDATA", r"C:\Windows\Temp"),
                   "TwinDeskPatchSetup.log")

P1_FROM = "ICAgICAgc2hvd0J0bi5kaXNhYmxlZCA9ICFyZWFkeTs="
P1_TO = "ICAgICAgc2hvd0J0bi5kaXNhYmxlZCA9ICEocmVhZHkgfHwgYnIubmF0aXZlTWlycm9yKTsgLy8gbmF0aXZlIG1pcnJvcjogdGhlIHBob25lIHNoYXJlcyBpdHMgc2NyZWVuIGl0c2VsZiAtIG5vIHdpcmVsZXNzIGRlYnVnZ2luZyBuZWVkZWQgKHNhbWUgYXMgaU9TKQ=="
P3_PAIRS = [
    ("c2hvd0J0bi5kaXNhYmxlZCA9ICFyZWFkeTs=", "c2hvd0J0bi5kaXNhYmxlZCA9ICEocmVhZHkgfHwgYnIubmF0aXZlTWlycm9yKTsgLy8gbmF0aXZlIG1pcnJvcjogdGhlIHBob25lIHNoYXJlcyBpdHMgc2NyZWVuIGl0c2VsZiAocGhvbmUuaW5mbyBjYXBzKSwgbm8gd2lyZWxlc3MgZGVidWdnaW5nIG5lZWRlZA=="),
    ("c2hvd0J0bi50aXRsZSA9IHJlYWR5ID8gJycgOg==", "c2hvd0J0bi50aXRsZSA9IChyZWFkeSB8fCBici5uYXRpdmVNaXJyb3IpID8gJycgOg=="),
    ("c3RhdGU6IHJlYWR5ID8gZGV2TmFtZSA6IHQoJ05lZWRzIHdpcmVsZXNzIGRlYnVnZ2luZyAoQ29ubmVjdGlvbiknKSwgcnVuOiAoKSA9PiByZWFkeSAmJiBhcGkucGhvbmVTY3JlZW4odHJ1ZSk=", "c3RhdGU6IChyZWFkeSB8fCBici5uYXRpdmVNaXJyb3IpID8gZGV2TmFtZSA6IHQoJ05lZWRzIHdpcmVsZXNzIGRlYnVnZ2luZyAoQ29ubmVjdGlvbiknKSwgcnVuOiAoKSA9PiAocmVhZHkgfHwgYnIubmF0aXZlTWlycm9yKSAmJiBhcGkucGhvbmVTY3JlZW4odHJ1ZSk=")
]
P4_FROM = "ICBvcGVuU2NyZWVuKCkgewogICAgY29uc3Qgb3BlbiA9IFsuLi50aGlzLnZpZXdzLnZhbHVlcygpXS5maW5kKCh2KSA9PiB2LmtpbmQgPT09ICdzY3JlZW4nKTsKICAgIGlmIChvcGVuKSByZXR1cm4gb3Blbi53aW4uc2hvdygpLCBvcGVuLndpbi5mb2N1cygpOw=="
P4_TO = "ICBvcGVuU2NyZWVuKCkgewogICAgLy8gMjAyNi0xMi0xNCBUd2luRGVzayDpuL/okpnnp7vmpI3ooaXkuIHvvJrlg7XlsLjnqpfmo4Dmn6XjgIJOYXRpdmVTY3JlZW4g5Lya6K+d5q275Lqh77yIMTIwcyDotoXml7YgX2ZhaWwgLwogICAgLy8g5a+556uv5pat5byAIGNsb3NlQWxs77yJ5ZCOIHdpbi5vbignY2xvc2VkJykg5LiN5Lya5pu/5oiR5Lus6ZSA5q+B6L+Z5Liq56qX5Y+j77yIc2Vzc2lvbi5jbG9zZWQg5Y+q5piv6KKrCiAgICAvLyDnva7nnJ/jgIHnqpflj6Pov5jlnKggdmlld3Mg6YeM77yJ44CC5Y6f5Luj56CBIHZpZXcg5a2Y5Zyo5Y2zIHNob3crZm9jdXMg5o+Q5YmN6L+U5ZueIOKGkiDnlKjmiLflho3ngrnjgIzmmL7npLrnqpflj6PjgI0KICAgIC8vIOawuOi/nOWPquWUpOi1t+m7keWxj+WDteWwuOeql+OAgeawuOS4jemHjeW7uuS8muivneOAgui/memHjOWFiOa4heaOieatu+S8muivneeahCBzY3JlZW4g56qX5Y+j77yM6K6p5LiL6Z2i6LWw5YWo5paw5Yib5bu66Lev5b6ECiAgICAvLyDvvIhfb3BlbiDihpIgX3N0YXJ0IOKGkiBOYXRpdmVTY3JlZW4uc3RhcnQg4oaSIOaWsCB3YW50IOKGkiDmiYvmnLrkvqfmlrAga2V577yJ44CCCiAgICBsZXQgem9tYmllID0gZmFsc2U7CiAgICBmb3IgKGNvbnN0IHYgb2YgWy4uLnRoaXMudmlld3MudmFsdWVzKCldKSB7CiAgICAgIGlmICh2LmtpbmQgPT09ICdzY3JlZW4nICYmIHYuc2Vzc2lvbiAmJiB2LnNlc3Npb24uY2xvc2VkKSB7CiAgICAgICAgem9tYmllID0gdHJ1ZTsKICAgICAgICB0aGlzLmNsb3NlKHYuaWQpOyAvLyB2LmVuZGluZz10cnVlIOKGkiB3aW4uY2xvc2UoKSDihpIgd2luLm9uKCdjbG9zZWQnKSDmuIUgc2Vzc2lvbiDlubYgZGVsZXRlKGlkKQogICAgICB9CiAgICB9CiAgICBpZiAoem9tYmllKSB0aGlzLmVtaXQoJ2NoYW5nZScpOwogICAgY29uc3Qgb3BlbiA9IFsuLi50aGlzLnZpZXdzLnZhbHVlcygpXS5maW5kKCh2KSA9PiB2LmtpbmQgPT09ICdzY3JlZW4nICYmICF2LmVuZGluZyk7CiAgICBpZiAob3BlbikgcmV0dXJuIG9wZW4ud2luLnNob3coKSwgb3Blbi53aW4uZm9jdXMoKTs="

PATCHES = [
    ("windows\\ui-phone.js", "br.nativeMirror", [(P1_FROM, P1_TO)]),
    ("windows\\mesh\\ui-phone.js", "br.nativeMirror", [(P1_FROM, P1_TO)]),
    ("shared\\ui-device-android.js", "br.nativeMirror", P3_PAIRS),
    ("windows\\phoneview.js", "zombie", [(P4_FROM, P4_TO)]),
]


def log(msg):
    line = datetime.now().strftime("%Y-%m-%d %H:%M:%S") + "  " + msg
    try:
        print(line)
    except Exception:
        pass
    try:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        pass


def dec(b64):
    return base64.b64decode(b64).decode("utf-8")


def apply_all():
    """Return (results, changed). results: list of (status, relpath, detail)."""
    results = []
    changed = 0
    if not os.path.isdir(APP):
        results.append(("ERROR", APP, "install dir not found - is TwinDesk 3.3.4 installed here?"))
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
        log("HEADLESS msgbox: " + title + " | " + text.replace("\n", " / ")[:200])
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
    summary = "\n".join(lines)
    log("---- summary ----\n" + summary)
    if bad:
        msgbox("Some patches could NOT be applied:\n\n" + summary +
               "\n\nNothing broken - see " + LOG + " for details.",
               "TwinDesk Patch Setup", 0x10)
        return 1
    if changed == 0:
        msgbox("All patches are already in place - nothing to do.\n\n" + summary,
               "TwinDesk Patch Setup", 0x40)
        return 0
    if HEADLESS:
        ask = 7  # headless test never restarts
    else:
        try:
            ask = ctypes.windll.user32.MessageBoxW(
                0, "Patches applied:\n\n" + summary +
                "\n\nRestart TwinDesk now so the fixes take effect?",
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
