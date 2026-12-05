#!/usr/bin/env python3
"""re32w_ldoff.py OFFHEX [size=3] : find 'ldr xT,[xN,#OFF]' (64-bit load) in code sections; prints rva + containing func"""
import sys
sys.argv_saved=sys.argv; 
src=open(__import__('os').path.join(__import__('os').path.dirname(__import__('os').path.abspath(__file__)),'re32w_tool.py')).read().split("if __name__")[0]
exec(src)
off=int(sys.argv[1],16); size=int(sys.argv[2]) if len(sys.argv)>2 else 3
want=(size<<30)|0x39400000|((off>>size)<<10)
from collections import defaultdict
res=defaultdict(list)
for n,va,vs,ro,rs,ch in CODE:
    sz=min(vs,rs)&~3
    words=struct.unpack_from('<%dI'%(sz//4),data,ro)
    for i,w in enumerate(words):
        if (w&0xfffffc00)==want:
            pc=va+i*4; f=func(pc); res[f[0] if f else 0].append(pc)
for f in sorted(res): print('fn %#x: %s'%(f,' '.join('%#x'%x for x in res[f])))
