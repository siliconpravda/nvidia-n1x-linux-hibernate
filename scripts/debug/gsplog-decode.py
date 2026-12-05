import sys,re
def load(fn):
    mem={}
    for l in open(fn):
        if l.startswith('D '):
            p=l.split()
            pa=int(p[1],16); off=int(p[2].rstrip(':'),16)
            for i,w in enumerate(p[3:]):
                mem[pa+off+i*8]=int(w,16)
    return mem
def base(fn):
    for l in open(fn):
        if l.startswith('page'): return int(l.split()[1][3:],16)
def recs(mem,b,nwords):
    put=mem.get(b,0)
    out=[]
    # data words indexed 1..; walk back from put
    size=nwords
    i=put
    n=0
    while i>1 and n<100000:
        idx=lambda k: b+8*(1+((k-1)%(size-1)))
        ts=mem.get(idx(i),0); hdr=mem.get(idx(i-1),0)
        nn=(hdr>>48)&0xff
        if nn<2 or nn>64 or i-nn<0: break
        args=[mem.get(idx(k),0) for k in range(i-nn+1,i-1)]
        out.append((i,ts,hdr&0xffffffff,hdr>>56,args))
        i-=nn; n+=1
        if put-i>=size-1: break
    return put,out[::-1]
if __name__=='__main__':
    fn=sys.argv[1]; off=int(sys.argv[2],16); nw=int(sys.argv[3],16)//8
    tmin=int(sys.argv[4]) if len(sys.argv)>4 else 0
    m=load(fn); b=base(fn)+off
    put,r=recs(m,b,nw)
    print('put',hex(put),'recs',len(r))
    for i,ts,o,lv,a in r:
        if ts>=tmin: print(i,ts,lv,hex(0x20000000+o),' '.join(hex(x) for x in a))
