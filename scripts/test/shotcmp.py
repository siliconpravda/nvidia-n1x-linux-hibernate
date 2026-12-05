#!/usr/bin/env python3
"""Compare two screenshots in the regions that never change by themselves (dock strip on
the right, top bar without the clock) and report the share of 8x8 blocks that differ.
The GPU compression-tag loss after hibernate shows as damaged 8x8 blocks in old textures.
usage: shotcmp.py BEFORE.png AFTER.png   -> prints 'RESULT=CLEAN|DAMAGED dock=..% bar=..%'"""
import sys
from PIL import Image, ImageChops
a = Image.open(sys.argv[1]).convert('RGB'); b = Image.open(sys.argv[2]).convert('RGB')
if a.size != b.size: print('RESULT=ERROR size', a.size, b.size); sys.exit(2)
W, H = a.size
def share(box):
    d = ImageChops.difference(a.crop(box), b.crop(box)).convert('L')
    w, h = d.size; bad = n = 0
    for y in range(0, h - 7, 8):
        for x in range(0, w - 7, 8):
            n += 1
            if d.crop((x, y, x + 8, y + 8)).getextrema()[1] > 48: bad += 1
    return 100.0 * bad / max(n, 1)
dock = share((W - 128, 64, W, H))
bar = max(share((0, 0, W // 2 - 300, 64)), share((W // 2 + 300, 0, W, 64)))
print('RESULT=%s dock=%.1f%% bar=%.1f%%' % ('DAMAGED' if max(dock, bar) > 3.0 else 'CLEAN', dock, bar))
