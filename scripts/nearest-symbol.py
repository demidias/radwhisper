#!/usr/bin/env python3
"""Lit `nm -n` sur l'entrée standard ; affiche le symbole qui contient l'adresse donnée."""
import sys

target = int(sys.argv[1], 16)
last = None
for line in sys.stdin:
    parts = line.split()
    if len(parts) < 3:
        continue
    try:
        addr = int(parts[0], 16)
    except ValueError:
        continue
    if addr <= target:
        last = (addr, parts[2])
    else:
        break
if last:
    print(f"{last[1]} +0x{target - last[0]:x}")
