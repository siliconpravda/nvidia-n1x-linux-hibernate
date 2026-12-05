#!/usr/bin/env python3
"""re34w_tool.py - same as re32w_tool.py but with the cache in the current scratchpad; extra cmds:
  ldb OFFHEX [size]   : loads (any size 0..3) 'ldr* wT,[xN,#OFF]' unsigned-offset form
  stb OFFHEX [size]   : stores
  str ADDR            : C string at RVA
"""
import sys,os
src=open(__import__('os').path.join(__import__('os').path.dirname(__import__('os').path.abspath(__file__)),'re32w_tool.py')).read()
src=src.replace("/tmp/claude-1000/s/699724650287/scratchpad/w/idx.pkl", os.environ.get('RE34W_CACHE','/tmp/claude-1000/s/857673063883/scratchpad/w/idx.pkl'))
pre,main=src.split("if __name__=='__main__':")
exec(pre)
def scan(off,size,store):
    from collections import defaultdict
    want=(size<<30)|(0x39000000 if store else 0x39400000)|((off>>size)<<10)
    res=defaultdict(list)
    for n,va,vs,ro,rs,ch in CODE:
        sz=min(vs,rs)&~3
        words=struct.unpack_from('<%dI'%(sz//4),data,ro)
        for i,w in enumerate(words):
            if (w&0xfffffc00)==want:
                pc=va+i*4; f=func(pc); res[f[0] if f else 0].append(pc)
    for f in sorted(res): print('fn %#x: %s'%(f,' '.join('%#x'%x for x in res[f])))
if __name__=='__main__':
    c=sys.argv[1]
    if c in('ldb','stb'):
        scan(int(sys.argv[2],16),int(sys.argv[3]) if len(sys.argv)>3 else 0,c=='stb')
    elif c=='str':
        o=rva2off(int(sys.argv[2],16)); e=data.find(b'\0',o); print(repr(data[o:e]))
        if e-o<=1:
            e=data.find(b'\0\0\0',o); print(repr(data[o:e+1].decode('utf-16le','replace')))
    else:
        exec("if True:"+main)
