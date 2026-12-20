#!/bin/zsh
# rollback-kext.sh — restore the original VoodooI2CHID.kext saved by install-kext.sh.
set -e
DIR=${0:A:h}
SRC=$DIR/backup/VoodooI2CHID.kext.orig
TARGET=/Volumes/EFI/EFI/OC/Kexts/VoodooI2CHID.kext

if [[ ! -d "$SRC/Contents" ]]; then
  echo "No pristine backup at $SRC" >&2
  exit 1
fi
if [[ ! -d "$(dirname "$TARGET")" ]]; then
  echo "EFI kext folder not found at $(dirname "$TARGET") — mount EFI first." >&2
  exit 1
fi

echo "==> Restoring original VoodooI2CHID.kext"
rm -rf "$TARGET"
cp -pR "$SRC" "$TARGET"
codesign --verify --verbose=2 "$TARGET"
plutil -p "$TARGET/Contents/Info.plist" | grep -E 'CFBundleShortVersionString|CFBundleVersion'
echo "Restored. Reboot to apply."
