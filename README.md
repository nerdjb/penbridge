# penbridge — real pen pressure & tilt for Wacom I2C touchscreens on Hackintosh

Fix for the pen on a Hackintosh Lenovo IdeaPad Flex 5 14ITL05 (OpenCore, VoodooI2C 2.9.1 +
VoodooI2CHID 1.0) where the Wacom I2C digitizer works only as a mouse pointer: no pressure, no
tilt, no real pen events in drawing apps.

**Live hardware verified on this laptop:** Wacom **`056A:5215`** over I2C (primary usage
`0x0D/0x04`, 1022-byte descriptor identical to the published `056A:5214` one).

| Pen field | Usage | Report | Size | Range |
|---|---|---|---|---|
| Tip Pressure | `0x0D/0x30` | id 6 | 16 bit | 0..4095 |
| X Tilt / Y Tilt | `0x0D/0x3D`, `0x0D/0x3E` | id 6 | signed 8 bit | −90..90° |
| In Range, Tip, Barrel, Eraser, Secondary Barrel | `0x0D/0x32`, `0x42`, `0x44`, `0x45/0x3C`, `0x5A` | id 6 | 1 bit each | 0..1 |
| X, Y | `0x01/0x30`, `0x01/0x31` | id 6 | 16 bit | 0..30931, 0..17399 |

Pressure and tilt are already in the HID descriptor, so the bug is in the driver, not the hardware.

## The bug in one line

`VoodooI2CTouchscreenHIDEventDriver::checkStylus()` passes VoodooI2C's internal transducer enum
(`Finger=0, Stylus=1, Puck=2`) straight into Apple's
`dispatchDigitizerEventWithTiltOrientation`, whose `DigitizerTransducerType` is
`Stylus=0, Puck=1, Finger=2, Hand=3`. The pen is dispatched as value `1` = **Puck** (mouse-like,
no pressure) instead of `0` = Stylus. Disassembly of the installed kext shows
`movl $0x1, %ecx` at `0x1c59` in `checkStylus()`.

OpenTabletDriver is not usable here: it has no I2C backend
([issue #4346](https://github.com/OpenTabletDriver/OpenTabletDriver/issues/4346)) and its macOS
output does not emit pen pressure/tilt. See [docs/DEVELOPER-NOTES.md](docs/DEVELOPER-NOTES.md)
for the full technical write-up.

## Two working paths

### Path A — kext patch (primary, recommended)

`kexts/penfix/VoodooI2CHID.kext` is the original EFI kext with that one immediate changed
`1 -> 0`, version `1.0.1-penfix`, ad-hoc re-signed. The pen is then dispatched as Apple Stylus;
no daemon, no extra permissions, no double input.

```sh
cd ~/penbridge
./install-kext.sh kexts/penfix/VoodooI2CHID.kext   # backs up the current EFI kext first
sudo reboot
```

Draw in Krita / OneNote / GoodNotes: you should get real pressure and tilt while the pen still
hovers and moves the cursor. Rollback: `./rollback-kext.sh` then reboot.

### Path B — suppressed kext + user-space bridge (guaranteed fallback)

`kexts/pen-suppressed/VoodooI2CHID.kext` makes `checkStylus()` return `false` immediately, so the
kext ignores the pen (touch via VoodooInput still works) and there is no double input.
`tools/penbridge` then reads the raw pen reports (report ID 6) from IOHID and posts real tablet
`CGEvent`s (mouse subtype `tabletPoint`, pressure `kCGTabletEventPointPressure`, X/Y tilt,
`tabletProximity` enter/leave).

```sh
cd ~/penbridge
./tools/penbridge --probe --pid 0x5215          # optional: decode raw pen reports, posts nothing
./install-kext.sh kexts/pen-suppressed/VoodooI2CHID.kext
sudo reboot
./tools/penbridge --verbose                     # move the pen over the screen; Ctrl-C to stop
./install-daemon.sh                             # optional: run at login as a LaunchAgent
```

`penbridge` needs two permissions in **System Settings → Privacy & Security**:
**Accessibility** (to post CGEvents) and **Input Monitoring** (to read HID reports). Add
`/usr/local/bin/penbridge` (or Terminal, for manual runs). Uninstall command is printed by
`install-daemon.sh`.

Do **not** use `--seize`: `IOHIDManagerOpen` succeeds, but the in-kernel kext owns the device and
no reports are delivered. Path B works without it because the suppression kext no longer consumes
the pen collection.

### What was verified on this machine (macOS 26, real hardware)

- `dump-wacom-descriptor.sh`: live 1022-byte descriptor from `ioreg` decodes with Tip Pressure
  0..4095 and X/Y Tilt −90..90 in report ID 6, Stylus collection `0x0D/0x20` present.
- `ioreg` / `hidutil`: `056A:5215` I2C device owned by `VoodooI2CTouchscreenHIDEventDriver`; no
  generic `IOHIDEventDriver` mouse service on it.
- Installed binary disassembly: `checkStylus()` passes type constant `1` (= Puck).
- `tools/penbridge --selftest` + `tools/pentest`: AppKit received
  `leftMouseDown / leftMouseDragged / leftMouseUp subtype=tabletPoint` with pressure
  `0.2471 / 0.4980 / 0.8980` and tilt `(0.111,−0.111) → (0.333,−0.333)`. The user-space CGEvent
  path works on this exact macOS install.
- `verify-kexts.sh`: parses the Mach-O headers and proves the patched kexts differ from the
  pristine backup only by the documented instruction bytes, the code signature, the LC_UUID and
  the size fields affected by re-signing.

Not verifiable without a reboot and physical pen input: whether Path A alone already gives
pressure in your specific drawing apps, and whether every app accepts synthetic tablet events
under Path B (use `tools/pentest` to distinguish OS/driver issues from app limitations).

## Repository layout

| Path | Purpose |
|---|---|
| `kexts/penfix/VoodooI2CHID.kext` | Path A: pen dispatched as Apple Stylus (`1.0.1-penfix`) |
| `kexts/pen-suppressed/VoodooI2CHID.kext` | Path B: kext ignores pen (`1.0.2-pen-suppressed`) |
| `backup/VoodooI2CHID.kext.orig/` | Pristine copy of the EFI kext (for diff + rollback) |
| `tools/hidscan.swift` / `tools/hidscan` | List HID devices, decode report descriptors, monitor values |
| `tools/penbridge.swift` / `tools/penbridge` | User-space pen → tablet CGEvent bridge (`--probe`, `--selftest`) |
| `tools/pentest.swift` / `tools/pentest` | GUI NSEvent logger showing tablet subtype, pressure, tilt |
| `install-kext.sh`, `rollback-kext.sh` | Install patched/original kext into `/Volumes/EFI/EFI/OC/Kexts` |
| `install-daemon.sh`, `com.penbridge.daemon.plist` | Install `penbridge` as a per-user LaunchAgent |
| `dump-wacom-descriptor.sh` | Extract the Wacom descriptor from `ioreg` and decode it (no permissions) |
| `verify-kexts.sh` | Mechanical proof that the kext patches are exact |
| `build.sh` | Compile the Swift tools and verify signatures/patches |
| `patches/voodooi2chid-stylus-type.patch` | Source-level diff + suppression snippet |
| `samples/` | Descriptor binaries (published 056A:5214 + live 056A:5215 dump) |
| `docs/DEVELOPER-NOTES.md` | How everything works, how the patches were made, how to rebuild from source |
| `LICENSE`, `THIRD-PARTY.md` | GPL-3.0 and provenance notes |
| `.github/workflows/ci.yml` | GitHub Actions: verify kexts, build tools, smoke-test decoder |

Rebuild tools at any time with `./build.sh`; check patched kexts with `./verify-kexts.sh`.

## Useful Terminal commands

```sh
# Which HID services exist and which driver owns them
hidutil list
hidutil list --matching '{"VendorID":1386}'        # 1386 = 0x056A Wacom
hidutil list --matching '{"PrimaryUsagePage":13}'  # Digitizer page 0x0D
kextstat | grep -i voodoo

# Attached driver tree for the digitizer
ioreg -w0 -l -r -c VoodooI2CTouchscreenHIDEventDriver | grep -E 'ProductID|VendorID|PrimaryUsage|IOClass'
ioreg -w0 -l -r -c VoodooI2CHIDDevice | grep -E 'ProductID|VendorID|DeviceUsagePairs'

# Dump + decode the live report descriptor (no Input Monitoring needed)
cd ~/penbridge && ./dump-wacom-descriptor.sh

# Full HID enumeration + descriptor analysis (needs Input Monitoring for the terminal)
./tools/hidscan
./tools/hidscan --all --tree --hex

# Live raw values (needs Input Monitoring; move the pen while it runs)
./tools/hidscan --monitor --vid 0x056A --pid 0x5215 --report 6

# Inspect a saved/published descriptor
./tools/hidscan --parse samples/wacom-056A-5214.hid.bin
```

The machine's digitizer reports PID `0x5215`; `penbridge` defaults to that. For a `056A:5214` unit
pass `--pid 0x5214`.

## penbridge report layout (report ID 6, 18 bytes)

```
byte 0   report ID (6)
byte 1   buttons: bit0 Tip Switch, bit1 Barrel Switch, bit2 Eraser, bit3 Invert,
                  bit4 Secondary Barrel Switch, bit5 In Range
byte 2-3 X uint16 LE (0..30931)      byte 4-5 Y uint16 LE (0..17399)
byte 6-7 Tip Pressure uint16 LE (0..4095)
byte 8-9 vendor                      byte 10-13 Transducer Serial Number
byte 14 vendor                       byte 15 Battery Strength
byte 16 X Tilt int8 (-90..90)        byte 17 Y Tilt int8 (-90..90)
```

Options: `--swap-xy`, `--invert-x`, `--invert-y`, `--maxx/--maxy/--maxpressure`, `--no-proximity`,
`--cg-device-id`, `--verbose`, `--probe`, `--probe-all`, `--selftest`, `--vid`, `--pid`,
`--report`. Use `tools/pentest` to see exactly what AppKit receives for pen input.

## Do not

- Do not send Wacom `FeatureInitReport` / AES feature reports (e.g. `AgI=`): they can put the
  digitizer in legacy mode (PID becomes `056A:0094`) until reboot.
- Do not use `--seize` with the stock kext.
- Do not try OpenTabletDriver for this internal I2C digitizer.

## Publishing this project to GitHub

Everything here is ready to be a git repository. The repo is ~1.1 MB (the two prebuilt kexts and
the backup are small), so committing the binaries is fine and saves users from needing Xcode.

### 1. Create an empty repository on github.com

1. Go to <https://github.com/new>.
2. **Repository name:** `penbridge` (or `wacom-i2c-pen-pressure`).
3. **Description:** `Real pen pressure and tilt for Wacom I2C digitizers on Hackintosh (VoodooI2CHID fix + user-space bridge)`.
4. Choose **Public** (or Private if you prefer). Do **not** tick "Add a README", "Add .gitignore"
   or "Choose a license" — the repo already has them.
5. Click **Create repository**.

### 2. Push from this folder

```sh
cd ~/penbridge
git init -b main
git add .
git status                       # check that nothing private is included
git commit -m "Fix Wacom I2C pen pressure/tilt: VoodooI2CHID patch + penbridge user-space bridge"
git remote add origin https://github.com/<YOUR_GITHUB_USERNAME>/penbridge.git
git push -u origin main
```

When git asks for a password, use a **Personal Access Token** (GitHub no longer accepts account
passwords). Create one at <https://github.com/settings/tokens> → *Generate new token (classic)* →
scope `repo` → copy it and paste it as the password. Or use SSH instead of HTTPS:

```sh
ssh-keygen -t ed25519 -C "your@email"        # if you do not have a key yet
pbcopy < ~/.ssh/id_ed25519.pub               # add it at https://github.com/settings/keys
git remote set-url origin git@github.com:<YOUR_GITHUB_USERNAME>/penbridge.git
git push -u origin main
```

With the GitHub CLI installed (`brew install gh`, then `gh auth login`):

```sh
gh repo create penbridge --public --source=. --remote=origin --push \
  --description "Real pen pressure and tilt for Wacom I2C digitizers on Hackintosh"
```

### 3. After pushing

- **About panel** (right side of the repo page → gear icon): tick **Releases** if you want
  downloadable kexts; optionally add topics `hackintosh`, `opencore`, `voodooi2c`, `wacom`,
  `tablet`, `pressure`, `macos`.
- **GitHub Actions** (`.github/workflows/ci.yml`) runs automatically on every push: it verifies the
  patched kexts are exact one-instruction diffs of the backup, re-signature metadata checks,
  compiles all Swift tools with `swiftc`, and smoke-tests the descriptor decoder. A red X means
  something was edited incorrectly.
- **Release** (optional, so non-technical users do not need git):
  `git tag -a v1.0.0 -m "VoodooI2CHID pen fix + penbridge 1.0"` then
  `git push origin v1.0.0`, then on GitHub: *Releases → Draft a new release → choose tag
  v1.0.0 → attach `kexts/penfix/VoodooI2CHID.kext` (zip it first) and the `tools/` binaries*.
  In the release notes tell users to download the kext zip, unzip, and run
  `./install-kext.sh ...` or copy it to `/Volumes/EFI/EFI/OC/Kexts/` with a backup of the old one.
- **License**: the repo is **GPL-3.0** because the patched kexts come from GPL-licensed
  VoodooI2C/VoodooI2CHID. GitHub may not detect the license automatically because of the
  patched binary contents; `LICENSE` and `THIRD-PARTY.md` already contain the full text and
  provenance. Keep the upstream attribution when publishing.
- **Security/privacy check before pushing:** `git status` and `git ls-files` — there are no
  personal paths, tokens, serial numbers or EFI configs in this folder; `manifest.txt` contains
  only SHA-256 hashes of the kext executables.

### 4. Updating the repo later

```sh
git add -A
git commit -m "Describe the change"
git push
```

If you edit a kext binary or the backup, update `manifest.txt` (`shasum -a 256`) and run
`./verify-kexts.sh` before pushing; CI will fail otherwise.
