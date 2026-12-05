#!/usr/bin/env python3
"""re32w_tool.py - static RE helper for w1742/nvlddmkm.sys (ARM64 PE).
usage:
  re32w_tool.py secs
  re32w_tool.py index                 (build cache)
  re32w_tool.py func RVA              (function containing RVA)
  re32w_tool.py dis RVA [END_RVA]     (objdump function or range)
  re32w_tool.py xref RVA [RVA2]       (adrp/add/ldr/adr refs into [RVA,RVA2))
  re32w_tool.py const HEX             (mov/movk built 32-bit constants, literal loads)
  re32w_tool.py callers RVA
  re32w_tool.py calls RVA             (BL targets in function)
  re32w_tool.py ptr RVA               (data qwords == imagebase+RVA)
"""
import sys, struct, os, pickle, subprocess, bisect
import os
F=os.environ.get('NVLDDMKM','nvlddmkm.sys')   # path to your own copy of the Windows ARM64 display driver
CACHE='/tmp/claude-1000/s/699724650287/scratchpad/w/idx.pkl'
BASE=0x140000000
data=open(F,'rb').read()
pe=struct.unpack_from('<I',data,0x3c)[0]
nsec=struct.unpack_from('<H',data,pe+6)[0]
opt=struct.unpack_from('<H',data,pe+20)[0]
so=pe+24+opt
SECS=[]
for i in range(nsec):
    n,vs,va,rs,ro=struct.unpack_from('<8sIIII',data,so+40*i)
    ch=struct.unpack_from('<I',data,so+40*i+36)[0]
    SECS.append((n.rstrip(b'\0').decode(),va,vs,ro,rs,ch))
def rva2off(r):
    for n,va,vs,ro,rs,ch in SECS:
        if va<=r<va+max(vs,rs):
            if r-va<rs: return ro+r-va
            return None
    return None
def off2rva(o):
    for n,va,vs,ro,rs,ch in SECS:
        if ro<=o<ro+rs: return va+o-ro
    return None
def secname(r):
    for n,va,vs,ro,rs,ch in SECS:
        if va<=r<va+max(vs,rs): return n
    return '?'
CODE=[s for s in SECS if s[5]&0x20000000]
def load_pdata():
    for n,va,vs,ro,rs,ch in SECS:
        if n=='.pdata':
            fn=[]
            for o in range(ro,ro+min(vs,rs),8):
                b,u=struct.unpack_from('<II',data,o)
                if b==0: continue
                if u&3:
                    ln=((u>>2)&0x7ff)*4
                else:
                    xo=rva2off(u)
                    ln=(struct.unpack_from('<I',data,xo)[0]&0x3ffff)*4 if xo else 0
                fn.append((b,ln))
            fn.sort()
            return fn
FN=load_pdata()
FNS=[f[0] for f in FN]
def func(r):
    i=bisect.bisect_right(FNS,r)-1
    if i<0: return None
    b,l=FN[i]
    # merge chained fragments is not attempted
    return (b,l) if r<b+l else (b,l,'outside')
def sx(v,b):
    return v-(1<<b) if v&(1<<(b-1)) else v
def build():
    refs=[]   # (target,src)
    calls=[]  # (target,src)
    consts=[] # (value,src)
    for n,va,vs,ro,rs,ch in CODE:
        sz=min(vs,rs)&~3
        words=struct.unpack_from('<%dI'%(sz//4),data,ro)
        page={}
        mov={}
        fset=set(FNS)
        for i,w in enumerate(words):
            pc=va+i*4
            if pc in fset: page={}; mov={}
            op=w>>24
            if (w&0x9f000000)==0x90000000: # adrp
                rd=w&31; imm=sx(((w>>5)&0x7ffff)<<2|((w>>29)&3),21)
                page[rd]=((pc&~0xfff)+(imm<<12))&0xffffffff; mov.pop(rd,None); continue
            if (w&0x9f000000)==0x10000000: # adr
                rd=w&31; imm=sx(((w>>5)&0x7ffff)<<2|((w>>29)&3),21)
                refs.append((pc+imm,pc)); page.pop(rd,None); continue
            if (w&0xfc000000)==0x94000000: # bl
                calls.append((pc+sx(w&0x3ffffff,26)*4,pc))
                for r in range(0,18): page.pop(r,None); mov.pop(r,None)
                continue
            if (w&0xfc000000)==0x14000000: # b (tail call candidates)
                t=pc+sx(w&0x3ffffff,26)*4
                if t in fset: calls.append((t,pc))
                continue
            if (w&0x7f800000)==0x11000000 and (w>>31)==1: # add x imm
                rd=w&31; rn=(w>>5)&31; imm=(w>>10)&0xfff
                if (w>>22)&1: imm<<=12
                if rn in page:
                    t=page[rn]+imm; refs.append((t,pc))
                    if rd==rn: page[rd]=t  # keep for chained offsets (approx)
                    else: page.pop(rd,None)
                else: page.pop(rd,None)
                mov.pop(rd,None); continue
            if (w&0x3b000000)==0x39000000: # ldr/str unsigned imm
                rn=(w>>5)&31; size=w>>30; imm=((w>>10)&0xfff)<<size
                if (w>>26)&1: size=0  # simd; scale approximations ignored
                if rn in page: refs.append((page[rn]+imm,pc))
                if (w>>22)&1 and not (w>>26)&1:
                    rt=w&31; page.pop(rt,None); mov.pop(rt,None)
                continue
            if (w&0x3b000000)==0x18000000: # ldr literal
                rt=w&31; t=pc+sx((w>>5)&0x7ffff,19)*4
                refs.append((t,pc))
                o=ro+(t-va)
                if 0<=t-va<sz-8 and not (w>>26)&1:
                    if (w>>30)&1: consts.append((struct.unpack_from('<Q',data,o)[0],pc))
                    else: consts.append((struct.unpack_from('<I',data,o)[0],pc))
                page.pop(rt,None); mov.pop(rt,None); continue
            if (w&0x7f800000)==0x52800000: # movz
                rd=w&31; hw=(w>>21)&3; v=((w>>5)&0xffff)<<(16*hw)
                mov[rd]=(v,pc); page.pop(rd,None)
                if hw: consts.append((v,pc))
                continue
            if (w&0x7f800000)==0x72800000: # movk
                rd=w&31; hw=(w>>21)&3
                if rd in mov:
                    v=mov[rd][0]; v=(v&~(0xffff<<(16*hw)))|(((w>>5)&0xffff)<<(16*hw))
                    mov[rd]=(v,pc); consts.append((v,pc))
                continue
            if (w&0x7f800000)==0x12800000: # movn
                rd=w&31; hw=(w>>21)&3; v=(~(((w>>5)&0xffff)<<(16*hw)))&(0xffffffffffffffff if w>>31 else 0xffffffff)
                mov[rd]=(v,pc); page.pop(rd,None); continue
            # generic: dest reg in low 5 bits for most data-processing; drop tracking
            rd=w&31
            if op&0x0e in (0x0a,0x0e,0x02) or (op&0x1f)==0x1a or (op&0x1f)==0x1b:
                page.pop(rd,None); mov.pop(rd,None)
    refs.sort(); calls.sort(); consts.sort()
    pickle.dump((refs,calls,consts),open(CACHE,'wb'))
    return refs,calls,consts
def idx():
    if os.path.exists(CACHE): return pickle.load(open(CACHE,'rb'))
    return build()
def dis(a,b):
    o=rva2off(a)
    out=subprocess.run(['objdump','-D','-b','binary','-m','aarch64','--adjust-vma=%#x'%(a-o),'--start-address=%#x'%a,'--stop-address=%#x'%b,F],capture_output=True,text=True).stdout
    return '\n'.join(out.split('\n')[7:])
def fstr(r):
    f=func(r)
    if not f: return '?'
    return 'fn %#x+%#x%s'%(f[0],r-f[0],' (outside len %#x)'%f[1] if len(f)>2 else '')
if __name__=='__main__':
    c=sys.argv[1]; A=[int(x,16) for x in sys.argv[2:]]
    if c=='secs':
        for s in SECS: print('%-9s rva %#9x vs %#9x off %#9x rs %#9x ch %#x'%s)
        print(len(FN),'pdata funcs')
    elif c=='index': r=build(); print([len(x) for x in r])
    elif c=='func': print(fstr(A[0]), secname(A[0]))
    elif c=='dis':
        if len(A)==1:
            f=func(A[0]); a,b=f[0],f[0]+f[1]
        else: a,b=A
        print(dis(a,b))
    elif c=='xref':
        refs=idx()[0]; lo=A[0]; hi=A[1] if len(A)>1 else lo+1
        i=bisect.bisect_left(refs,(lo,0))
        while i<len(refs) and refs[i][0]<hi:
            print('%#x <- %#x %s'%(refs[i][0],refs[i][1],fstr(refs[i][1]))); i+=1
    elif c=='const':
        cs=idx()[2]; i=bisect.bisect_left(cs,(A[0],0))
        while i<len(cs) and cs[i][0]==A[0]:
            print('%#x at %#x %s'%(cs[i][0],cs[i][1],fstr(cs[i][1]))); i+=1
    elif c=='callers':
        cl=idx()[1]; i=bisect.bisect_left(cl,(A[0],0))
        while i<len(cl) and cl[i][0]==A[0]:
            print('%#x %s'%(cl[i][1],fstr(cl[i][1]))); i+=1
    elif c=='calls':
        f=func(A[0]); cl=idx()[1]
        for t,s in sorted(cl,key=lambda x:x[1]) if False else [(t,s) for t,s in cl if f[0]<=s<f[0]+f[1]]:
            print('%#x -> %#x'%(s,t))
    elif c=='ptr':
        import re
        pat=struct.pack('<Q',BASE+A[0]); p=0
        while True:
            p=data.find(pat,p)
            if p<0: break
            print('file %#x rva %s %s'%(p,hex(off2rva(p) or 0),secname(off2rva(p) or 0))); p+=8
