#!/usr/bin/env python3
"""One-step build: assemble joydiag.asm with 64tass, then wrap it as joydiag.crt."""
import os
import shutil
import subprocess
import sys

here = os.path.dirname(os.path.abspath(__file__))
os.chdir(here)

if shutil.which("64tass") is None:
    sys.exit("64tass not found on PATH. Install it (see README.md, section 'Tools') and try again.")

steps = (
    ["64tass", "-C", "-b", "-a", "-o", "joydiag.bin", "joydiag.asm"],
    [sys.executable, "make_crt.py", "joydiag.bin", "joydiag.crt"],
)
for cmd in steps:
    if subprocess.call(cmd) != 0:
        sys.exit(1)
print("Build OK -> joydiag.crt")
