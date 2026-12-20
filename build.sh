#!/bin/zsh
# build.sh — compile the Swift tools and verify the prebuilt binaries.
#
# Usage:
#   ./build.sh              compile tools into ./tools (macOS, Xcode CLT)
#   ./build.sh --verify     just verify signatures / checksums (used by CI too)
set -e
ROOT=${0:A:h}
cd "$ROOT"

if [[ "$1" == "--verify" ]]; then
  echo "==> Checking kext signatures"
  codesign --verify --verbose=2 kexts/penfix/VoodooI2CHID.kext
  codesign --verify --verbose=2 kexts/pen-suppressed/VoodooI2CHID.kext
  echo "==> Checking Info.plist version / identifiers"
  for k in kexts/penfix/VoodooI2CHID.kext kexts/pen-suppressed/VoodooI2CHID.kext; do
    id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$k/Contents/Info.plist")
    ver=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$k/Contents/Info.plist")
    [[ "$id" == "com.alexandred.VoodooI2CHID" ]] || { echo "$k: unexpected bundle id $id"; exit 1; }
    echo "$k: $id $ver"
  done
  echo "==> Checking that the patch bytes differ from the pristine backup as expected"
  ./verify-kexts.sh
  exit 0
fi

CC_SWIFT=${SWIFTC:-swiftc}
for name in hidscan penbridge pentest; do
  echo "==> swiftc $name"
  "$CC_SWIFT" -O -swift-version 5 "tools/$name.swift" -o "tools/$name"
done
chmod +x tools/hidscan tools/penbridge tools/pentest

echo "==> Verifying kexts"
./build.sh --verify
echo "Build OK."
