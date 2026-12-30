#!/usr/bin/env python3
"""Skip zero padding after the built-in module signing cert (6.18.39+).

6.18.39 pads the built-in module signing cert to 8 bytes in
certs/system_certificates.S and module_cert_size includes the padding, so
x509_load_certificate_list() logs "Problem parsing in-kernel X.509
certificate list" at every boot. A certificate never starts with 0.
Ported from dessert-x86 kernel/isa_emu_patch/upstream_fixes.py item #4.
Idempotent.
"""
import pathlib
import sys

root = (sys.argv[1] if len(sys.argv) > 1 else '/build/src').rstrip('/')
path = pathlib.Path(root, 'crypto/asymmetric_keys/x509_loader.c')
code = path.read_text()
old = '\twhile (p < end) {\n\t\t/* Each cert begins with an ASN.1 SEQUENCE tag and must be more\n'
new = (
    '\twhile (p < end) {\n'
    '\t\t/* gbos: skip the zero padding certs/system_certificates.S puts after the module cert */\n'
    '\t\tif (*p == 0) {\n'
    '\t\t\tp++;\n'
    '\t\t\tcontinue;\n'
    '\t\t}\n'
    '\t\t/* Each cert begins with an ASN.1 SEQUENCE tag and must be more\n'
)
if new in code or 'skip the zero padding certs/system_certificates.S' in code:
    print('already applied: x509_loader: skip the module cert padding')
    sys.exit(0)
if code.count(old) != 1:
    sys.exit(f'ANCHOR NOT FOUND exactly once for x509_loader in {path} ({code.count(old)} times)')
path.write_text(code.replace(old, new, 1))
print('applied: x509_loader: skip the module cert padding')
