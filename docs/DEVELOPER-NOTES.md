# Developer notes — how this project works

This document is for people reading or maintaining the code: what the problem was, what each
file does, how the kext patches were produced, how to reproduce/verify them, and how to rebuild
from upstream source.

## 1. The bug in one picture

```
Wacom 056A:5215 (I2C)  --HID report ID 6 (18 bytes)-->
  VoodooI2CHID.kext : VoodooI2CTouchscreenHIDEventDriver
    checkStylus():
      stylus->type  == kDigitiserTransducerStylus == 1   (VoodooI2C internal enum)
      dispatchDigitizerEventWithTiltOrientation(..., type = 1, ...)
                                         |
                                         v
      IOHIDEventService::DigitizerTransducerType  enum (Apple):
        0 = Stylus, 1 = Puck, 2 = Finger, 3 = Hand
      => macOS sees a PUCK: cursor moves, no pen pressure -> apps treat it as a mouse
```

The descriptor is fine: the pen collection has `Tip Pressure` (0..4095) and `X/Y Tilt` (−90..90).
The driver creates a `VoodooI2CDigitiserStylus` and computes normalized pressure/tilt correctly —
it just labels the event with the wrong transducer type constant.

Two enums:

| Value | VoodooI2C `DigitiserTransducerType` | Apple `DigitizerTransducerType` |
|---|---|---|
| 0 | Finger | **Stylus** |
| 1 | **Stylus** | Puck |
| 2 | Puck | Finger |
| 3 | — | Hand |

## 2. Why two paths?

**Path A — kext only (`kexts/penfix/VoodooI2CHID.kext`)**
Change the single instruction that loads the type argument in `checkStylus()` from `1` to `0`.
The kext then dispatches the pen as Apple Stylus. Apps that read tablet NSEvents (Krita/Qt,
OneNote, GoodNotes, …) get pressure and tilt from the kernel driver directly. No daemon, no
permissions, no double input.

**Path B — suppressed kext + `penbridge` (`kexts/pen-suppressed/VoodooI2CHID.kext`)**
Make `checkStylus()` return `false` immediately, so the kext no longer consumes pen reports and
no longer emits pen mouse events (touch still works through the VoodooInput part). Then
`tools/penbridge` opens the same IOHID device from user space, reads report ID 6 and posts
`CGEvent`s whose mouse subtype is `tabletPoint` with `kCGTabletEventPointPressure`,
`kCGTabletEventTiltX/Y`, etc.
This is the guaranteed path: it was verified end-to-end on the target machine with synthetic
reports. It needs Accessibility + Input Monitoring permissions for the binary, because that is
how macOS gates event posting and HID reading.

Why not OpenTabletDriver? OTD has no I2C backend (issue #4346, "no plans to fix") and its macOS
output posts plain mouse events without pressure or tilt. Why not DriverKit? Requires Apple
entitlements that a Hackintosh cannot get without SIP changes; the kext route is exactly what
VoodooI2C already uses in this EFI.

## 3. Repository layout

```
.
├── README.md                       user-facing overview, install, diagnostics
├── docs/DEVELOPER-NOTES.md         this file
├── tools/
│   ├── hidscan.swift  / hidscan    HID enumerator + report-descriptor decoder + value monitor
│   ├── penbridge.swift / penbridge user-space HID -> tablet CGEvent bridge
│   └── pentest.swift  / pentest    GUI NSEvent logger to verify tablet events
├── kexts/
│   ├── penfix/VoodooI2CHID.kext          Path A (pen dispatched as Apple Stylus)
│   └── pen-suppressed/VoodooI2CHID.kext  Path B (checkStylus() disabled)
├── backup/VoodooI2CHID.kext.orig/        pristine copy from the laptop EFI (for diff + rollback)
├── patches/voodooi2chid-stylus-type.patch  source-level diff and suppression snippet
├── samples/                               HID report descriptor binaries (5214 published, 5215 live)
├── install-kext.sh / rollback-kext.sh     install into /Volumes/EFI/EFI/OC/Kexts with backups
├── install-daemon.sh / com.penbridge.daemon.plist  LaunchAgent for penbridge
├── dump-wacom-descriptor.sh               extract + decode descriptor from ioreg
├── verify-kexts.sh                        mechanically proves the kexts are exact patches
├── build.sh                               builds Swift tools + verifies kexts
├── manifest.txt                           SHA-256 of original and patched executables
├── LICENSE                                GPL-3.0 (upstream VoodooI2C/VoodooI2CHID is GPL)
└── THIRD-PARTY.md                         provenance and license notes
```

## 4. How the kext binaries were made

The machine has only Command Line Tools (no `xcodebuild`), so instead of rebuilding VoodooI2CHID
from source, the installed kext binary was patched at the instruction level.

1. `backup/VoodooI2CHID.kext.orig/` is the pristine copy from `/Volumes/EFI/EFI/OC/Kexts/VoodooI2CHID.kext`.
   `manifest.txt` records its SHA-256.
2. Disassemble `checkStylus`:

   ```sh
   otool -tV backup/VoodooI2CHID.kext.orig/Contents/MacOS/VoodooI2CHID | \
     awk '/VoodooI2CTouchscreenHIDEventDriver::checkStylus.*:$/,/retq/' | c++filt | less
   ```

   Around the virtual call at `0x1c76` (vtable slot `0x920`) you see:

   ```
   0x1c59  movl $0x1, %ecx         ; 3rd argument (after this, timestamp, ID) = transducer type
   ...
   0x1c76  callq *0x920(%r14)      ; dispatchDigitizerEventWithTiltOrientation
   ```

   `ecx = 1` is `kDigitiserTransducerStylus` from VoodooI2C's enum, which Apple reads as Puck.
3. Path A: change `b9 01 00 00 00` at file offset `0x1c59` to `b9 00 00 00 00`
   (`movl $0, %ecx` = `kDigitizerTransducerTypeStylus`), bump `CFBundleVersion`/short version in
   `Contents/Info.plist`, and re-sign ad-hoc:
   `codesign --force --sign - --timestamp=none VoodooI2CHID.kext`.
4. Path B: at the start of `checkStylus` (`0x1a2c`) write `31 c0 c3` (`xor eax,eax; ret`) followed
   by 13 `nop`s, bump the version, re-sign ad-hoc.
5. Because re-signing replaces the Mach-O code signature blob, the file shrinks (234944 → 233328
   bytes) and the `LC_UUID` + `LC_CODE_SIGNATURE.datasize` + `__LINKEDIT.filesize` fields change.
   `verify-kexts.sh` parses the Mach-O load commands and proves that **no other code/data byte
   before the signature blob differs** from the pristine backup, and that the disassembly at the
   patch site is exactly the documented change.

The patches are tied to this exact binary (the one installed in this laptop's EFI). Do not apply
the offsets to a different VoodooI2CHID build; for other versions rebuild from source (section 6).

## 5. How the tools work

### tools/hidscan.swift
- Lists IOHID devices using `IOHIDManager` (default matching: primary usage page `0x0D` so macOS
  does not require Input Monitoring just to enumerate digitizers; `--all` matches everything).
- Parses the raw HID report descriptor (`kIOHIDReportDescriptorKey`) with a small HID descriptor
  state machine (global/local/main items, report IDs, logical ranges, collections).
- Prints a human-readable tree and a summary that flags: Digitizer page `0x0D`, Pen `0x02`,
  Stylus `0x20`, Tip Pressure `0x30`, Tilt `0x3D/0x3E`, In Range `0x32`, Tip Switch `0x42`,
  Barrel `0x44/0x5A`, Eraser `0x45`, and the report IDs.
- `--parse FILE` decodes a saved binary (or hex text).
- `--monitor` registers an `IOHIDValue` callback and prints live element values.

### tools/penbridge.swift
- `IOHIDManager` matched on VID/PID (default `056A:5215`), report ID 6.
- Report layout after the report ID byte (18 bytes total):
  `+0` buttons (bit0 Tip Switch, bit1 Barrel, bit2 Eraser, bit3 Invert, bit4 Secondary Barrel,
  bit5 In Range), `+1/+3` X/Y u16 LE, `+5` Tip Pressure u16 LE, `+7` vendor u16, `+9` serial u32,
  `+13` vendor u8, `+14` battery u8, `+15` X Tilt i8, `+16` Y Tilt i8.
- State machine maps hover → `mouseMoved`, tip → `leftMouseDown/Dragged/Up`, side button/eraser →
  right button, proximity enter/leave → `tabletProximity`.
- Each posted mouse `CGEvent` carries: `mouseEventSubtype = 1` (tabletPoint),
  `tabletEventDeviceID`, `tabletEventPointButtons`, `tabletEventPointX/Y`, `mouseEventPressure`
  and `tabletEventPointPressure` (0..1), `tabletEventTiltX/Y` (−1..1), `tabletEventRotation`,
  `tabletEventTangentialPressure`; posted to `.cghidEventTap` with `.maskNonCoalesced`.
- Coordinates are scaled from the pen logical maximum (30931 × 17399) to the main display.
- Deduplicates identical reports arriving from more than one matched HID service within 4 ms.
- `--probe` decodes reports without posting; `--selftest` feeds a synthetic stroke through the
  exact same state machine and event posting code (no HID needed) — that is how the CGEvent path
  was verified with `pentest`.

### tools/pentest.swift
- Minimal AppKit app: opens a centered window and installs a local `NSEvent` monitor for mouse
  and tablet events. Prints subtype, pressure, absolute X/Y, tilt, rotation, device ID. Used to
  confirm `penbridge --selftest` produces real `NSEventSubtypeTabletPoint` events with pressure
  and tilt.

## 6. Rebuilding from upstream source (other machines / other versions)

Requirements: full Xcode (not just CLT), `git`, the submodules of VoodooI2C, and
[MacKernelSDK](https://github.com/acidanthera/MacKernelSDK).

```sh
git clone --recursive https://github.com/VoodooI2C/VoodooI2C.git
cd VoodooI2C
git clone https://github.com/acidanthera/MacKernelSDK.git ../MacKernelSDK
cd "VoodooI2C Satellites/VoodooI2CHID"
# apply the source-level change from patches/voodooi2chid-stylus-type.patch:
#   checkStylus(): pass kDigitizerTransducerTypeStylus instead of stylus->type
xcodebuild -project VoodooI2CHID.xcodeproj -scheme VoodooI2CHID -configuration Release \
  -derivedDataPath /tmp/voodoo-build CODE_SIGNING_ALLOWED=NO build
# then ad-hoc sign and install:
codesign --force --sign - --timestamp=none /tmp/voodoo-build/Build/Products/Release/VoodooI2CHID.kext
```

Note: the source tree must match the VoodooI2C version installed in EFI (VoodooI2C 2.9.1 here);
mixing a VoodooI2CHID binary built from a newer master with an older loaded VoodooI2C can fail to
resolve symbols. The prebuilt kexts in this repository avoid that problem entirely because they
are patches of the exact installed binary.

## 7. Reproducing the verification locally

```sh
./build.sh --verify        # signatures + exact-diff check + disassembly check
./build.sh                 # compile the Swift tools, then verify
./dump-wacom-descriptor.sh # live descriptor from ioreg
./tools/penbridge --selftest --verbose   # synthetic stroke; run ./tools/pentest in parallel
```

The GitHub Actions workflow in `.github/workflows/ci.yml` runs `verify-kexts.sh`, `build.sh
--verify`, `build.sh`, and a descriptor-decoder smoke test on a macOS runner on every push.
