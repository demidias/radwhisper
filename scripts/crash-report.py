#!/usr/bin/env python3
"""Résume un rapport de plantage macOS (.ips) : exception et pile du fil fautif."""
import json
import sys

raw = open(sys.argv[1]).read()
_, _, body = raw.partition("\n")
d = json.loads(body)
print(d.get("exception"), d.get("termination", {}).get("indicator"))
imgs = d.get("usedImages", [])
for th in d.get("threads", []):
    if th.get("triggered"):
        for f in th.get("frames", [])[:30]:
            i = f.get("imageIndex")
            img = imgs[i].get("name", "?") if i is not None and i < len(imgs) else "?"
            print(f"  {img}  {f.get('symbol', '?')}  +{f.get('symbolLocation', f.get('imageOffset'))}")
