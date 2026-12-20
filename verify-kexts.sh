#!/bin/zsh
# verify-kexts.sh — prove that the kexts in kexts/ are exactly the pristine backup
# plus the documented code-byte change and the bookkeeping that re-signing alters.
#
# What re-signing changes besides the code patch:
#   - LC_UUID value (the code directory's hash is tied to the identifier/version)
#   - LC_CODE_SIGNATURE datasize and __LINKEDIT filesize (the ad-hoc signature shrank)
#   - everything from LC_CODE_SIGNATURE dataoff to EOF (the signature blob itself)
# Everything else before the signature blob must be byte-identical to the backup.
set -e
ROOT=${0:A:h}
cd "$ROOT"

python3 - "$ROOT/backup/VoodooI2CHID.kext.orig/Contents/MacOS/VoodooI2CHID" "$ROOT" <<'PY'
import sys, struct

orig_path, root = sys.argv[1], sys.argv[2]
orig = open(orig_path, 'rb').read()

def parse(path):
    b = open(path, 'rb').read()
    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved = struct.unpack_from('<IIIIIIII', b, 0)
    if magic != 0xfeedfacf:
        raise SystemExit(f'{path}: not a 64-bit little-endian Mach-O (magic {magic:#x})')
    info = {'bookkeeping': [], 'sig': None, 'entryoff': None}
    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from('<II', b, off)
        if cmd == 0x19:  # LC_SEGMENT_64
            name = b[off + 8:off + 24].split(b'\0')[0]
            filesize_off = off + 48  # cmd(4)+cmdsize(4)+segname(16)+vmaddr(8)+vmsize(8)+fileoff(8) -> filesize
            if name == b'__LINKEDIT':
                info['bookkeeping'].append(('__LINKEDIT.filesize', filesize_off, 8))
        elif cmd == 0x1b:  # LC_UUID
            info['bookkeeping'].append(('LC_UUID.uuid', off + 8, 16))
        elif cmd == 0x1d:  # LC_CODE_SIGNATURE
            dataoff, datasize = struct.unpack_from('<II', b, off + 8)
            info['sig'] = (dataoff, datasize)
            info['bookkeeping'].append(('LC_CODE_SIGNATURE.datasize', off + 12, 4))
        elif cmd == 0x80000022:  # LC_DYLD_CHAINED_FIXUPS? not expected in kext; ignore
            pass
        off += cmdsize
    if info['sig'] is None or not any(n == 'LC_UUID.uuid' for n, _, _ in info['bookkeeping']):
        raise SystemExit(f'{path}: missing LC_UUID or LC_CODE_SIGNATURE')
    return b, info

ob, oi = parse(orig_path)
print(f'pristine backup: {len(ob)} bytes, code signature @ {oi["sig"][0]:#x}+{oi["sig"][1]}')

# Offsets/fields that may legitimately differ because of re-signing.
def bookkeeping_bytes(info, src):
    allowed = {}
    for name, off, size in info['bookkeeping']:
        if name == 'LC_UUID.uuid':
            # The UUID's *new* value differs; any value is allowed here.
            for k in range(size):
                allowed[off + k] = None  # wildcard
        else:
            for k in range(size):
                allowed[off + k] = None
    return allowed

def check(name, rel, patch_off, old_hex, new_hex):
    path = f'{root}/{rel}/Contents/MacOS/VoodooI2CHID'
    nb, ni = parse(path)
    if ni['sig'][0] != oi['sig'][0]:
        raise SystemExit(f'FAIL {name}: code signature dataoff moved ({oi["sig"][0]:#x} -> {ni["sig"][0]:#x})')

    p_old, p_new = bytes.fromhex(old_hex), bytes.fromhex(new_hex)
    # Bytes inside the patch window that must equal the new instruction bytes.
    patch_window = {patch_off + k: p_new[k] for k in range(len(p_new))}
    # Only the bytes that actually differ between old and new instruction matter for the diff.
    must_differ = {patch_off + k for k in range(len(p_old)) if p_old[k] != p_new[k]}
    re_sign = bookkeeping_bytes(ni, nb)

    diffs = [(i, ob[i], nb[i]) for i in range(oi['sig'][0]) if ob[i] != nb[i]]
    code = []
    for i, a, b in diffs:
        if i in patch_window:
            if b != patch_window[i]:
                raise SystemExit(f'FAIL {name}: patch byte @ {i:#x} is {b:#02x}, expected {patch_window[i]:02x}')
            code.append(i)
        elif i in re_sign:
            pass
        else:
            raise SystemExit(f'FAIL {name}: unexpected code change @ {i:#x}: {a:#02x} -> {b:#02x}')

    changed = {d[0] for d in diffs}
    missing = sorted(must_differ - changed)
    if missing:
        raise SystemExit(f'FAIL {name}: expected patched bytes not changed at {[hex(i) for i in missing]}')
    # Also make sure the unchanged bytes inside the patched instruction still match the new encoding.
    for i, want in patch_window.items():
        if nb[i] != want:
            raise SystemExit(f'FAIL {name}: patched instruction byte @ {i:#x} is {nb[i]:02x}, expected {want:02x}')

    print(f'{name}: file size {len(ob)} -> {len(nb)}; code-signature blob {oi["sig"][1]} -> {ni["sig"][1]} bytes; '
          f'{len(diffs) - len(code)} bookkeeping bytes changed (LC_UUID + signature/LINKEDIT sizes)')
    print(f'  PASS {name}: the only code change is {old_hex} -> {new_hex} at {patch_off:#x} ({len(code)} byte(s) changed); '
          f'every other code/data byte before the signature is identical to the backup.')

check('penfix (type 1 -> 0)', 'kexts/penfix/VoodooI2CHID.kext', 0x1c59, 'b901000000', 'b900000000')
check('pen-suppressed (checkStylus -> return false)', 'kexts/pen-suppressed/VoodooI2CHID.kext', 0x1a2c,
      '554889e54157415641554154534883ec', '31c0c3' + '90' * 13)
PY

echo "==> Verifying the disassembly of both patched kexts"
otool -tV kexts/penfix/VoodooI2CHID.kext/Contents/MacOS/VoodooI2CHID 2>/dev/null | grep -q '0000000000001c59[[:space:]]*movl[[:space:]]*\$0x0, %ecx' \
  || { echo "FAIL: penfix disassembly does not show movl \$0x0, %ecx at 0x1c59"; exit 1; }
otool -tV kexts/pen-suppressed/VoodooI2CHID.kext/Contents/MacOS/VoodooI2CHID 2>/dev/null | grep -A1 -q '^0000000000001a2c[[:space:]]*xorl[[:space:]]*%eax, %eax' \
  || { echo "FAIL: pen-suppressed disassembly does not start checkStylus with xorl %eax,%eax"; exit 1; }
echo "PASS: disassembly matches the documented patches."
