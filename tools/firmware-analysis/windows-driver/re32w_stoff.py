#!/usr/bin/env python3
"""re32w_stoff.py OFFHEX SIZE(0-3) [l|s|b] : find str/ldr (unsigned-offset) with given offset; also stp/ldp covering are NOT handled"""
import sys
exec(open(__import__('os').path.join(__import__('os').path.dirname(__import__('os').path.abspath(__file__)),'re32w_tool.py')).read().split("if __name__")[0])
off=int(sys.argv[1],16); size=int(sys.argv[2]); kind=sys.argv[3] if len(sys.argv)>3 else 'b'
for n,va,vs,ro,rs,ch in CODE:
    sz=min(vs,rs)&~3
    words=struct.unpack_from('<%dI'%(sz//4),data,ro)
    for i,w in enumerate(words):
        if (w&0xff800000)==((size<<30)|0x39000000) and ((w>>10)&0xfff)==(off>>size):
            ld=(w>>22)&1
            if kind=='b' or (kind=='l' and ld) or (kind=='s' and not ld):
                pc=va+i*4; print('%#x: %s r%d,[x%d,#%#x]  %s'%(pc,'ldr' if ld else 'str',w&31,(w>>5)&31,off,fstr(pc)))
