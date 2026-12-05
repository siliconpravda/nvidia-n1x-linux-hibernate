#!/usr/bin/env python3
"""re32w_slots.py START END [slot...] : in an NVOC init_funcTable function [START,END), list 'str xR,[x0,#slot]' with the adrp/add target last loaded into xR.
Prints: slot(dec) store_rva target_rva"""
import sys
exec(open(__import__('os').path.join(__import__('os').path.dirname(__import__('os').path.abspath(__file__)),'re32w_tool.py')).read().split("if __name__")[0])
a=int(sys.argv[1],16); b=int(sys.argv[2],16); want=set(int(x) for x in sys.argv[3:])
o=rva2off(a); words=struct.unpack_from('<%dI'%((b-a)//4),data,o)
page={}; val={}
for i,w in enumerate(words):
    pc=a+i*4
    if (w&0x9f000000)==0x90000000:
        rd=w&31; imm=sx(((w>>5)&0x7ffff)<<2|((w>>29)&3),21); page[rd]=((pc&~0xfff)+(imm<<12)); continue
    if (w&0xffc00000)==0x91000000:
        rd=w&31; rn=(w>>5)&31
        if rn in page: val[rd]=(page[rn]+((w>>10)&0xfff),pc)
        continue
    if (w&0xffc00000)==0xf9000000:
        rt=w&31; rn=(w>>5)&31; off=((w>>10)&0xfff)*8
        if rn==0 and rt in val and (not want or off in want):
            print(off, hex(pc), hex(val[rt][0]), 'adr@%#x'%val[rt][1])
