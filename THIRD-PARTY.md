# Third-party notices and provenance

## Upstream projects

This repository builds on and/or redistributes modified binaries from:

- **VoodooI2C** — <https://github.com/VoodooI2C/VoodooI2C> — GPL-3.0 (per upstream `README.md` / `LICENSE.txt`)
- **VoodooI2CHID** — <https://github.com/VoodooI2C/VoodooI2CHID> — the satellite driver of VoodooI2C

The files in `kexts/penfix/VoodooI2CHID.kext` and `kexts/pen-suppressed/VoodooI2CHID.kext`
are modified versions of the `VoodooI2CHID.kext` that was installed in this laptop's
OpenCore EFI (`/Volumes/EFI/EFI/OC/Kexts/VoodooI2CHID.kext`, version 1.0, ad-hoc signed).
A pristine copy of that binary is kept in `backup/VoodooI2CHID.kext.orig/` for diffing and
rollback. The patches are documented in `patches/voodooi2chid-stylus-type.patch` and
verified mechanically by `verify-kexts.sh`.

Because the upstream license is GPL-3.0, the patched kext binaries (and this repository's
original code) are distributed under **GPL-3.0**. If you redistribute the kexts, keep the
license, this notice, and the corresponding source/patch information with them.

## Not included

- No code or binaries from OpenTabletDriver are included. OTD was evaluated and rejected
  for this device: it has no I2C backend (<https://github.com/OpenTabletDriver/OpenTabletDriver/issues/4346>)
  and its macOS virtual mouse does not emit pen pressure/tilt.
- No code from `peetzweg/opendisplay` is included; it was only used as an API reference
  for `CGEvent` tablet fields (Apple's documented CoreGraphics API).
- No Wacom driver binaries or firmware are included. The report descriptor samples in
  `samples/` come from Linux hardware dumps
  (<https://github.com/linuxwacom/wacom-hid-descriptors>) and from the live `ioreg` dump
  on this laptop.

## Apple APIs

`penbridge` uses public CoreGraphics and IOKit HID user-space APIs
(`CGEvent.tabletPoint`/`tabletProximity`, `IOHIDManager`, `IOHIDDevice`). No Apple private
headers or Apple binaries are redistributed.
