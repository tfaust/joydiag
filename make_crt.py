#!/usr/bin/env python3
"""Wrap an 8K raw cartridge image (loaded at $8000) in a standard VICE .crt file.

usage: make_crt.py joydiag.bin joydiag.crt
Hardware type 0 (normal cartridge), EXROM=0, GAME=1  ->  8K ROML at $8000.
"""
import struct
import sys

binfile, crtfile = sys.argv[1], sys.argv[2]
data = open(binfile, "rb").read()
if len(data) > 8192:
    sys.exit("image is larger than 8K: %d bytes" % len(data))
data += b"\xff" * (8192 - len(data))

name = b"JOYDIAG JOYSTICK CIA1 DIAGNOSTIC"[:32].ljust(32, b"\0")
header = b"C64 CARTRIDGE   " + struct.pack(">IHHBB6x", 0x40, 0x0100, 0, 0, 1) + name
chip = b"CHIP" + struct.pack(">IHHHH", 16 + len(data), 0, 0, 0x8000, len(data)) + data

with open(crtfile, "wb") as f:
    f.write(header + chip)
print("wrote %s (%d bytes)" % (crtfile, len(header + chip)))
