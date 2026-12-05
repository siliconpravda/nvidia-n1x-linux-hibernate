#!/usr/bin/env python3
"""re32w_movz.py HEX16 [HEX16...] : find movz/orr-imm 'mov xN,#imm16' (hw=0) for given 16-bit values, and add/sub #imm12 forms"""
import sys
exec(open(__import__('os').path.join(__import__('os').path.dirname(__import__('os').path.abspath(__file__)),'re32w_tool.py')).read().split("if __name__")[0])
vals=set(int(x,16) for x in sys.argv[1:])
for n,va,vs,ro,rs,ch in CODE:
    sz=min(vs,rs)&~3
    words=struct.unpack_from('<%dI'%(sz//4),data,ro)
    for i,w in enumerate(words):
        if (w&0x7fe00000)==0x52800000 and ((w>>5)&0xffff) in vals:
            pc=va+i*4; print('%#x: mov #%#x  %s'%(pc,(w>>5)&0xffff,fstr(pc)))
