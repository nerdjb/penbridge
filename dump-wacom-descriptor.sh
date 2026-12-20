#!/bin/zsh
# dump-wacom-descriptor.sh — extract the live Wacom I2C HID report descriptor from
# ioreg (no Input Monitoring permission needed) and decode it with ./hidscan.
set -e
DIR=${0:A:h}
TMP=$(mktemp /tmp/wacom-desc.XXXXXX)
ioreg -w0 -l -r -c IOHIDInterface | python3 -c '
import sys, re
data = sys.stdin.read()
blocks = re.split(r"(?=^\s*[| +\-]*\+-o )", data, flags=re.M)
best = b""
for b in blocks:
    if "\"VendorID\" = 1386" not in b:      # 1386 == 0x056A (Wacom)
        continue
    m = re.search(r"\"ReportDescriptor\" = <([0-9a-fA-F]+)>", b)
    if m:
        raw = bytes.fromhex(m.group(1))
        if len(raw) > len(best):
            best = raw
if not best:
    sys.exit("No Wacom (VendorID 1386 / 0x056A) HID ReportDescriptor found in ioreg.")
sys.stdout.buffer.write(best)
' > "$TMP"
echo "Extracted $(wc -c < "$TMP" | tr -d ' ') bytes from ioreg:"
"$DIR/tools/hidscan" --parse "$TMP"
rm -f "$TMP"
