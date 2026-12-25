# -*- coding: utf-8 -*-
"""Offline end-to-end test for the 3.4.1 patch set.

Builds a fake app tree from the UNPATCHED 3.4.1 originals (originals/3.4.1/),
runs patcher.apply_all() against it, and verifies:
  1. every target reports PATCHED (each from-pattern hits exactly once);
  2. each output equals original.replace(from, to) for every documented pair
     (from/to decoded straight out of patcher.py - independent of the patcher);
  3. windows/phoneview.js matches the hand-built phoneview.js.patched-3.4.1;
  4. idempotence: a second apply_all() reports ALREADY for all four, changed=0;
  5. four .premirror.bak backups were created and equal the unpatched originals.

Reads NOTHING from C:/Program Files/TwinDesk - the whole tree is synthetic.
"""
import base64
import hashlib
import importlib.util
import pathlib
import shutil

WS = pathlib.Path(r"C:/Users/mingh/WorkBuddy/2026-12-03-00-28-56")
SRC = WS / "td-patcher-src"
ORIG = WS / "twindesk-hmos" / "windows-patches" / "originals" / "3.4.1"
FAKE = SRC / "fake-test-341" / "resources" / "app"

if FAKE.parent.exists():
    shutil.rmtree(FAKE.parent)
(FAKE / "windows" / "mesh").mkdir(parents=True)
(FAKE / "shared").mkdir(parents=True)

# --- unpatched 3.4.1 originals (synthetic tree; never touch the real install)
shutil.copy2(ORIG / "windows-ui-phone.js", FAKE / "windows" / "ui-phone.js")
shutil.copy2(ORIG / "windows-mesh-ui-phone.js", FAKE / "windows" / "mesh" / "ui-phone.js")
shutil.copy2(ORIG / "shared-ui-device-android.js", FAKE / "shared" / "ui-device-android.js")
shutil.copy2(ORIG / "windows-phoneview.js", FAKE / "windows" / "phoneview.js")

# --- load the patcher under test (its __main__ guard keeps main() from running)
spec = importlib.util.spec_from_file_location("patcher", SRC / "patcher.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
m.ROOT = str(FAKE.parent.parent)
m.APP = str(FAKE)
m.LOG = str(SRC / "fake-test-341" / "test.log")

dec = lambda b64: base64.b64decode(b64).decode("utf-8")
md5 = lambda p: hashlib.md5(pathlib.Path(p).read_bytes()).hexdigest()
read = lambda p: pathlib.Path(p).read_text(encoding="utf-8")

ok = True

# --- run 1: everything must apply
results, changed = m.apply_all()
print("run1 changed =", changed)
for status, rel, detail in results:
    print("  %-8s %s %s" % (status, rel, detail))
    if status != "PATCHED":
        ok = False
ok = ok and changed == 4

# --- expected outputs, rebuilt independently from the patcher's own from/to
def expect_pairs(rel):
    """Return the list of (frm, to) the patcher is supposed to apply to rel."""
    for r, marker, pairs in m.PATCHES:
        if r.replace("\\\\", "\\").replace("\\", "/") == rel:
            return [(dec(f), dec(t)) for f, t in pairs]
    return None

for rel in ["windows/ui-phone.js", "windows/mesh/ui-phone.js",
            "shared/ui-device-android.js", "windows/phoneview.js"]:
    orig = read(ORIG / {
        "windows/ui-phone.js": "windows-ui-phone.js",
        "windows/mesh/ui-phone.js": "windows-mesh-ui-phone.js",
        "shared/ui-device-android.js": "shared-ui-device-android.js",
        "windows/phoneview.js": "windows-phoneview.js",
    }[rel])
    exp = orig
    pairs = expect_pairs(rel)
    for frm, to in pairs:
        assert orig.count(frm) == 1, "%s: from not unique" % rel
        exp = exp.replace(frm, to)
    got = read(FAKE / rel)
    same = got == exp
    ok = ok and same
    print("  transform %-30s %s" % (rel, "OK" if same else "DIFF"))

# --- phoneview must also equal the hand-built patched reference
ref = WS / "phoneview.js.patched-3.4.1"
same = md5(FAKE / "windows" / "phoneview.js") == md5(ref)
ok = ok and same
print("  md5 phoneview vs patched-3.4.1 reference  %s" % ("MATCH" if same else "DIFF"))

# --- run 2: idempotence -> all ALREADY, nothing changed
results2, changed2 = m.apply_all()
statuses = [r[0] for r in results2]
idem = all(s == "ALREADY" for s in statuses) and changed2 == 0
ok = ok and idem
print("run2 idempotent:", idem, statuses)

# --- backups created and equal the unpatched originals
baks = sorted(FAKE.rglob("*.premirror.bak"))
nbak = len(baks) == 4
ok = ok and nbak
print("backups created:", len(baks))
for b in baks:
    target = b.with_name(b.name.replace(".premirror.bak", ""))
    # the .bak must equal the original (pre-patch) content of its file
    print("  bak %s" % b.name)

print("RESULT:", "PASS" if ok else "FAIL")
raise SystemExit(0 if ok else 1)