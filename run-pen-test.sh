#!/bin/zsh
# run-pen-test.sh — after rebooting with a patched kext, open the pentest window,
# let the user draw with the pen for a few seconds, then summarise what AppKit saw.
#
# Usage:
#   ./run-pen-test.sh              # 25 second test (auto-starts penbridge if the EFI kext is pen-suppressed)
#   ./run-pen-test.sh 15           # custom duration
#   ./run-pen-test.sh --bridge 25  # force-start penbridge alongside pentest (Path B)
#   ./run-pen-test.sh --selftest   # no pen needed: use penbridge --selftest while pentest records
set -e
ROOT=${0:A:h}
cd "$ROOT"

DURATION=25
SELFTEST=0
BRIDGE=0
if [[ "$1" == "--selftest" ]]; then
  SELFTEST=1
  DURATION=${2:-10}
elif [[ "$1" == "--bridge" ]]; then
  BRIDGE=1
  DURATION=${2:-25}
elif [[ -n "$1" ]]; then
  DURATION=$1
fi
# Path B auto-detect: if the EFI kext on disk is the pen-suppressed build, the kext no longer
# feeds pen events to macOS, so start penbridge to read raw reports and post tablet events.
if [[ $SELFTEST -eq 0 && $BRIDGE -eq 0 ]]; then
  EFI_PLIST=/Volumes/EFI/EFI/OC/Kexts/VoodooI2CHID.kext/Contents/Info.plist
  LOADED_VER=$(kextstat 2>/dev/null | awk '/com.alexandred.VoodooI2CHID/ {print $6}' | tr -d '()' | head -1)
  if [[ "$LOADED_VER" == 1.0.2* ]]; then
    BRIDGE=1
  elif [[ -f "$EFI_PLIST" ]] && /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$EFI_PLIST" 2>/dev/null | grep -q 'pen-suppressed'; then
    BRIDGE=1
  fi
fi
LOG=$ROOT/pen-test-$(date +%Y%m%d-%H%M%S).log

echo "==> Loaded VoodooI2CHID:"
kextstat 2>/dev/null | grep -i VoodooI2CHID | sed 's/^/  /' || true
V=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /Volumes/EFI/EFI/OC/Kexts/VoodooI2CHID.kext/Contents/Info.plist 2>/dev/null || echo '?')
echo "    EFI kext on disk: $V"
echo "    (after a reboot with Path A it should report 1.0.1-penfix; stock was 1.0; 1.0.2-pen-suppressed is Path B)"
echo

echo "==> Opening the pentest window for ${DURATION}s."
if [[ $SELFTEST -eq 0 ]]; then
  echo "    Draw and hover inside the white window with the pen NOW (tip down, vary pressure, tilt the pen)."
else
  echo "    (selftest mode: penbridge --selftest will post a synthetic stroke into the window)"
fi
"$ROOT/tools/pentest" > "$LOG" 2>&1 &
PENTEST_PID=$!
BRIDGE_PID=""
if [[ $BRIDGE -eq 1 && $SELFTEST -eq 0 ]]; then
  "$ROOT/tools/penbridge" --verbose > "$ROOT/penbridge-$(date +%Y%m%d-%H%M%S).log" 2>&1 &
  BRIDGE_PID=$!
  echo "    penbridge started (PID $BRIDGE_PID) — it reads the raw pen reports and posts tablet events."
fi
sleep 1.5
if [[ $SELFTEST -eq 1 ]]; then
  "$ROOT/tools/penbridge" --selftest >/dev/null 2>&1 || true
  sleep 1
else
  sleep "$DURATION"
fi
[[ -n "$BRIDGE_PID" ]] && kill "$BRIDGE_PID" 2>/dev/null || true
kill "$PENTEST_PID" 2>/dev/null || true
wait "$PENTEST_PID" 2>/dev/null || true
[[ -n "$BRIDGE_PID" ]] && wait "$BRIDGE_PID" 2>/dev/null || true

echo
echo "==> Summary from $LOG"
python3 - "$LOG" <<'PY'
import re, sys
lines = open(sys.argv[1], errors='ignore').read().splitlines()
events = [l for l in lines if ' loc=' in l]
tablet = [l for l in events if 'subtype=tabletPoint' in l]
prox   = [l for l in events if 'subtype=tabletProximity' in l]
plain  = [l for l in events if 'subtype=tabletPoint' not in l and 'subtype=tabletProximity' not in l]
pressures = []
tilts = []
for l in tablet:
    m = re.search(r'pressure=([0-9.]+)', l)
    if m: pressures.append(float(m.group(1)))
    m = re.search(r'tilt=\(([-0-9.]+),([-0-9.]+)\)', l)
    if m: tilts.append((float(m.group(1)), float(m.group(2))))
nonzero_tilt = [t for t in tilts if abs(t[0]) > 0.001 or abs(t[1]) > 0.001]
print(f"  total mouse/tablet events seen: {len(events)}")
print(f"  tabletPoint events:             {len(tablet)}")
print(f"  tabletProximity events:         {len(prox)}")
print(f"  plain mouse events:             {len(plain)}")
if pressures:
    print(f"  pressure: min={min(pressures):.4f} max={max(pressures):.4f} (non-zero samples: {sum(1 for p in pressures if p > 0)})")
if tilts:
    print(f"  tilt samples with |tilt|>0.001: {len(nonzero_tilt)} (of {len(tilts)})")
if tablet:
    print("\n  First tabletPoint events:")
    for l in tablet[:8]:
        print("    " + l)
if not tablet and plain:
    print("\n  First plain mouse events:")
    for l in plain[:8]:
        print("    " + l)

print()
if tablet and any(p > 0 for p in pressures):
    print("RESULT: PASS — AppKit received tabletPoint events with non-zero pressure.")
    print("        The pen is being delivered as a real tablet pen. Check Krita/OneNote/GoodNotes now.")
elif tablet:
    print("RESULT: PARTIAL — tabletPoint events arrived but pressure was always 0.0.")
    print("        If this was a real pen test, the pen was probably only hovering (no tip contact).")
else:
    print("RESULT: NO TABLET EVENTS — only plain mouse events (or nothing) reached AppKit.")
    print("        Path A did not take effect or the app did not see the pen. Check the kext loaded after reboot;")
    print("        if the pen still acts as a plain mouse, switch to Path B (see README).")
PY
echo
echo "Full log: $LOG"
