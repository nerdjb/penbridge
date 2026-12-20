#!/bin/zsh
# install-kext.sh — replace VoodooI2CHID.kext in the mounted EFI with one of the
# pre-patched builds, after backing up the currently installed copy.
#
# Usage:
#   ./install-kext.sh kexts/penfix/VoodooI2CHID.kext           # Path A (pen fix)
#   ./install-kext.sh kexts/pen-suppressed/VoodooI2CHID.kext  # Path B (pen suppressed, use penbridge)
#
# Reboot after running. Roll back with ./rollback-kext.sh
set -e
DIR=${0:A:h}
SRC=${1:-}
EFI_KEXTS=/Volumes/EFI/EFI/OC/Kexts
TARGET=$EFI_KEXTS/VoodooI2CHID.kext

if [[ -z "$SRC" || ! -d "$SRC/Contents" ]]; then
  echo "usage: $0 <path-to-VoodooI2CHID.kext>" >&2
  exit 2
fi
if [[ ! -d "$EFI_KEXTS" ]]; then
  echo "EFI kext folder not found at $EFI_KEXTS" >&2
  echo "Mount your OpenCore EFI first (e.g. sudo diskutil mount diskXs1)." >&2
  exit 1
fi

# Make sure the immutable original is saved before touching anything.
if [[ ! -d "$DIR/backup/VoodooI2CHID.kext.orig" && -d "$TARGET" ]]; then
  echo "==> Saving pristine backup to $DIR/backup/VoodooI2CHID.kext.orig"
  cp -pR "$TARGET" "$DIR/backup/VoodooI2CHID.kext.orig"
fi
STAMP=$(date +%Y%m%d-%H%M%S)
if [[ -d "$TARGET" ]]; then
  mkdir -p "$DIR/backup/history"
  echo "==> Saving current EFI kext to $DIR/backup/history/VoodooI2CHID.kext.$STAMP"
  cp -pR "$TARGET" "$DIR/backup/history/VoodooI2CHID.kext.$STAMP"
fi

echo "==> Installing $SRC -> $TARGET"
rm -rf "$TARGET"
cp -pR "$SRC" "$TARGET"

echo "==> Verifying signature"
codesign --verify --verbose=2 "$TARGET"
echo "==> Installed version:"
plutil -p "$TARGET/Contents/Info.plist" | grep -E 'CFBundleShortVersionString|CFBundleVersion'
echo
echo "Done. Reboot to load the new kext."
echo "After reboot, verify with:  kextstat | grep -i VoodooI2C"
echo "If anything is wrong, run:  $DIR/rollback-kext.sh  and reboot."
