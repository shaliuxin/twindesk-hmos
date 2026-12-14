# -*- coding: utf-8 -*-
"""Offline end-to-end test: build a fake app tree from the UNPATCHED originals,
run patcher.apply_all() against it, and compare the results byte-for-byte with
the known-good patched files (installed app / workspace)."""
import hashlib
import importlib.util
import pathlib
import shutil

WS = pathlib.Path(r"C:/Users/mingh/WorkBuddy/2026-12-03-00-28-56")
SRC = WS / "td-patcher-src"
APP_INST = pathlib.Path(r"C:/Program Files/TwinDesk/resources/app")
FAKE = SRC / "fake-test" / "resources" / "app"

if FAKE.parent.exists():
    shutil.rmtree(FAKE.parent)
(FAKE / "windows" / "mesh").mkdir(parents=True)
(FAKE / "shared").mkdir(parents=True)

# unpatched originals
# windows/ui-phone.js: reverse-patch the installed file to reconstruct its original
PATCHED_LINE = ("      showBtn.disabled = !(ready || br.nativeMirror); "
                "// native mirror: the phone shares its screen itself "
                "- no wireless debugging needed (same as iOS)")
ORIG_LINE = "      showBtn.disabled = !ready;"
win_src = (APP_INST / "windows" / "ui-phone.js").read_text(encoding="utf-8")
assert win_src.count(PATCHED_LINE) == 1
(FAKE / "windows" / "ui-phone.js").write_text(
    win_src.replace(PATCHED_LINE, ORIG_LINE), encoding="utf-8", newline="")
# mesh/ui-phone.js: the workspace backup IS the mesh original
shutil.copy2(WS / "ui-phone.js.mesh.bak", FAKE / "windows" / "mesh" / "ui-phone.js")
shutil.copy2(APP_INST / "shared" / "ui-device-android.js.premirror.bak",
             FAKE / "shared" / "ui-device-android.js")
shutil.copy2(WS / "phoneview.js.orig-3.3.4", FAKE / "windows" / "phoneview.js")

# load patcher module (the __main__ guard keeps main() from running)
spec = importlib.util.spec_from_file_location("patcher", SRC / "patcher.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
m.ROOT = str(FAKE.parent.parent)
m.APP = str(FAKE)
m.LOG = str(SRC / "fake-test" / "test.log")

results, changed = m.apply_all()
md5 = lambda p: hashlib.md5(pathlib.Path(p).read_bytes()).hexdigest()

print("changed =", changed)
ok = True
for status, rel, detail in results:
    print("  %-8s %s %s" % (status, rel, detail))
    if status != "PATCHED":
        ok = False

expect = [
    ("windows/ui-phone.js", APP_INST / "windows" / "ui-phone.js"),
    ("windows/mesh/ui-phone.js", APP_INST / "windows" / "mesh" / "ui-phone.js"),
    ("shared/ui-device-android.js", APP_INST / "shared" / "ui-device-android.js"),
    ("windows/phoneview.js", WS / "phoneview.js.patched"),
]
for rel, ref in expect:
    got, want = md5(FAKE / rel), md5(ref)
    same = got == want
    ok = ok and same
    print("  md5 %-28s %s  %s" % (rel, got[:12], "MATCH" if same else "DIFF vs " + want))

# backups were created next to the fakes
baks = list(FAKE.rglob("*.premirror.bak"))
print("backups created:", len(baks))
ok = ok and len(baks) == 4

print("RESULT:", "PASS" if ok else "FAIL")
raise SystemExit(0 if ok else 1)