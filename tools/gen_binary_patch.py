#!/usr/bin/env python3
"""Generate a POSIX printf+dd binary patch from an original and patched file.

Usage:
  gen_binary_patch.py [--comment TEXT] [--max-run N] ORIG PATCHED OUT
  gen_binary_patch.py --self-test

Output format (same as usb/patched/hwc-cleanup.patch and sysui-login.patch):
  # <comment>
  orig <sha256 of ORIG>
  new <sha256 of PATCHED>
  at <decimal_offset> <octal_escaped_bytes>

Every `at` line carries contiguous changed bytes as 3-digit octal escapes
(`\\000`..`\\377`), split into chunks of at most --max-run bytes (default 256)
so BusyBox ash `printf` stays well within shell argument limits.
"""
import argparse
import hashlib
import os
import sys
import tempfile


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def encode_octal(chunk: bytes) -> str:
    return ''.join(f'\\{b:03o}' for b in chunk)


def diff_runs(orig: bytes, new: bytes, max_run: int = 256):
    if len(orig) != len(new):
        raise ValueError(f'length mismatch: orig={len(orig)} new={len(new)}')
    if max_run < 1:
        raise ValueError(f'max_run must be >= 1, got {max_run}')
    runs = []
    n = len(orig)
    i = 0
    while i < n:
        if orig[i] == new[i]:
            i += 1
            continue
        start = i
        i += 1
        while i < n and orig[i] != new[i] and (i - start) < max_run:
            i += 1
        runs.append((start, new[start:i]))
    return runs


def format_patch(orig: bytes, new: bytes, comment: str = '', max_run: int = 256) -> str:
    if len(orig) != len(new):
        raise ValueError(f'length mismatch: orig={len(orig)} new={len(new)}')
    orig_sha = sha256_bytes(orig)
    new_sha = sha256_bytes(new)
    runs = diff_runs(orig, new, max_run=max_run)
    lines = []
    if comment:
        clean = ' '.join(comment.splitlines()).strip()
        if clean:
            lines.append(f'# {clean}')
    lines.append(f'orig {orig_sha}')
    lines.append(f'new {new_sha}')
    for offset, chunk in runs:
        lines.append(f'at {offset} {encode_octal(chunk)}')
    return '\n'.join(lines) + '\n'


def apply_patch_bytes(orig: bytes, patch_text: str) -> bytes:
    orig_want = None
    new_want = None
    out = bytearray(orig)
    for raw in patch_text.splitlines():
        line = raw.strip()
        if not line or line.startswith('#'):
            continue
        parts = line.split()
        kind = parts[0]
        if kind == 'orig' and len(parts) == 2:
            orig_want = parts[1]
        elif kind == 'new' and len(parts) == 2:
            new_want = parts[1]
        elif kind == 'at' and len(parts) == 3:
            off = int(parts[1], 10)
            s = parts[2]
            if len(s) % 4 != 0:
                raise ValueError(f'invalid octal byte string at {off}')
            bs = bytearray()
            for j in range(0, len(s), 4):
                tok = s[j:j + 4]
                if tok[0] != '\\':
                    raise ValueError(f'invalid escape {tok!r} at {off}')
                bs.append(int(tok[1:], 8))
            if off < 0 or off + len(bs) > len(out):
                raise ValueError(f'patch range {off}+{len(bs)} out of bounds ({len(out)})')
            out[off:off + len(bs)] = bs
        else:
            raise ValueError(f'unrecognized patch line: {raw!r}')
    if not orig_want or not new_want:
        raise ValueError('patch missing orig or new header')
    got_orig = sha256_bytes(orig)
    if got_orig != orig_want:
        raise ValueError(f'orig sha256 mismatch: got {got_orig}, expected {orig_want}')
    result = bytes(out)
    got_new = sha256_bytes(result)
    if got_new != new_want:
        raise ValueError(f'new sha256 mismatch: got {got_new}, expected {new_want}')
    return result


def self_test() -> int:
    # 1. Contiguous runs + NUL + 0x25 ('%') + 0x5c ('\\') + high bytes
    orig = bytes(range(256)) + b'\x00' * 16
    new = bytearray(orig)
    new[0] = 0xff
    new[1] = 0x25  # '%' must be octal-escaped so printf format never triggers
    new[2] = 0x5c  # '\\'
    new[3] = 0x00
    new[100:105] = b'\x90\x90\x90\x90\x90'
    new[-1] = 0x42
    new_b = bytes(new)
    txt = format_patch(orig, new_b, comment='self-test')
    lines = txt.splitlines()
    assert lines[0] == '# self-test'
    assert lines[1].startswith('orig ')
    assert lines[2].startswith('new ')
    at_lines = [l for l in lines if l.startswith('at ')]
    assert len(at_lines) == 3, f'expected 3 runs, got {len(at_lines)}: {at_lines}'
    assert apply_patch_bytes(orig, txt) == new_b

    # 2. Max-run splitting
    orig2 = b'\x00' * 10
    new2 = b'\x01' * 10
    txt2 = format_patch(orig2, new2, max_run=4)
    at2 = [l for l in txt2.splitlines() if l.startswith('at ')]
    assert [int(l.split()[1]) for l in at2] == [0, 4, 8]
    assert apply_patch_bytes(orig2, txt2) == new2

    # 3. Length mismatch rejected
    try:
        format_patch(b'abc', b'abcd')
        raise AssertionError('expected ValueError on length mismatch')
    except ValueError:
        pass

    # 4. End-to-end CLI test with temp files
    with tempfile.TemporaryDirectory() as td:
        p_orig = os.path.join(td, 'orig.bin')
        p_new = os.path.join(td, 'new.bin')
        p_out = os.path.join(td, 'out.patch')
        with open(p_orig, 'wb') as f:
            f.write(orig)
        with open(p_new, 'wb') as f:
            f.write(new_b)
        rc = main([p_orig, p_new, p_out, '--comment', 'cli test'])
        assert rc == 0
        with open(p_out, 'r', encoding='ascii') as f:
            assert apply_patch_bytes(orig, f.read()) == new_b

    print('GEN_BINARY_PATCH_SELF_TEST_PASS')
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description='Generate POSIX printf+dd binary patch.')
    parser.add_argument('--self-test', action='store_true', help='run internal self-test')
    parser.add_argument('--comment', default='', help='header comment line')
    parser.add_argument('--max-run', type=int, default=256, help='max bytes per `at` line')
    parser.add_argument('orig', nargs='?', help='path to original unmodified binary')
    parser.add_argument('patched', nargs='?', help='path to patched binary')
    parser.add_argument('out', nargs='?', help='output .patch file path')
    args = parser.parse_args(argv)

    if args.self_test:
        return self_test()

    if not args.orig or not args.patched or not args.out:
        parser.error('ORIG, PATCHED, and OUT are required (or pass --self-test)')

    with open(args.orig, 'rb') as f:
        orig = f.read()
    with open(args.patched, 'rb') as f:
        patched = f.read()

    if len(orig) != len(patched):
        print(f'ERROR: length mismatch: {args.orig}={len(orig)} vs {args.patched}={len(patched)}',
              file=sys.stderr)
        return 1

    txt = format_patch(orig, patched, comment=args.comment, max_run=args.max_run)
    runs = sum(1 for l in txt.splitlines() if l.startswith('at '))
    changed_bytes = sum(1 for a, b in zip(orig, patched) if a != b)

    out_dir = os.path.dirname(os.path.abspath(args.out))
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)
    with open(args.out, 'w', encoding='ascii') as f:
        f.write(txt)

    # Round-trip verify before exiting
    assert apply_patch_bytes(orig, txt) == patched
    print(f'wrote {args.out}: size={len(orig)} changed_bytes={changed_bytes} runs={runs} '
          f'patch_bytes={len(txt)} orig={sha256_bytes(orig)} new={sha256_bytes(patched)}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
