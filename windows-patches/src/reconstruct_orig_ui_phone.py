# -*- coding: utf-8 -*-
"""Reconstruct the UNPATCHED original of windows/ui-phone.js.

Why this file is needed: the other three patched files each have a clean original
backup (.premirror.bak for ui-device-android, ui-phone.js.mesh.bak for the mesh
variant, phoneview.js.orig-3.3.4 for phoneview). The windows/ (non-mesh)
ui-phone.js was patched by an early .ps1 script that did NOT create a .premirror.bak,
and ui-phone.js.prod.bak turned out to be the PATCHED state (md5 identical to the
installed file). So no clean original existed. This script recreates it by applying
the exact inverse of patch #1 (a single-line, count==1 replacement).

The inverse is deterministic: patch #1 replaces exactly one line
    "      showBtn.disabled = !ready;"
with exactly one line
    "      showBtn.disabled = !(ready || br.nativeMirror); // native mirror: ..."
So replacing the patched line back to the original restores the original byte-exact
(verified by test_patch_offline.py, which reverse-patches then re-patches to identity).
"""
import hashlib
import pathlib

WS = pathlib.Path(r"C:/Users/mingh/WorkBuddy/2026-12-03-00-28-56")
APP = pathlib.Path(r"C:/Program Files/TwinDesk/resources/app")
SRC = APP / "windows" / "ui-phone.js"          # currently patched
DST = WS / "ui-phone.js.orig-3.3.4"            # reconstructed original

PATCHED = ("      showBtn.disabled = !(ready || br.nativeMirror); "
           "// native mirror: the phone shares its screen itself "
           "- no wireless debugging needed (same as iOS)")
ORIGINAL = "      showBtn.disabled = !ready;"

s = SRC.read_text(encoding="utf-8", newline="")
n = s.count(PATCHED)
print("patched-line occurrences in installed file:", n)
assert n == 1, "expected exactly 1 occurrence; aborting (do NOT trust a fuzzy match)"
orig = s.replace(PATCHED, ORIGINAL)

# verify the reconstruction
assert orig.count("br.nativeMirror") == 0, "nativeMirror marker should be gone"
assert orig.count(ORIGINAL) == 1, "original line should appear exactly once"
# line count must be unchanged (single-line swap)
assert orig.count("\n") == s.count("\n"), "line count changed unexpectedly"

DST.write_text(orig, encoding="utf-8", newline="")
md5 = lambda p: hashlib.md5(pathlib.Path(p).read_bytes()).hexdigest()
print("wrote", DST)
print("orig md5 :", md5(DST))
print("patched  :", md5(SRC), "(installed)")
print("RECONSTRUCT-OK")