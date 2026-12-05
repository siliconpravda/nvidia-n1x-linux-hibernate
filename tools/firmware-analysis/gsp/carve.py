import sys,struct
src,out=sys.argv[1],sys.argv[2]
d=open(src,'rb').read()
# parse ELF64 section headers to find .fwimage
shoff=struct.unpack_from('<Q',d,0x28)[0]; shentsize,shnum,shstrndx=struct.unpack_from('<HHH',d,0x3a)
secs=[]
for i in range(shnum):
    n,t,fl,addr,off,size=struct.unpack_from('<IIQQQQ',d,shoff+i*shentsize)
    secs.append((n,off,size))
stro=secs[shstrndx][1]
for n,off,size in secs:
    name=d[stro+n:d.index(b'\0',stro+n)].decode()
    if name=='.fwimage':
        open(out,'wb').write(d[off:off+size]); print('fwimage',hex(off),hex(size))
img=open(out,'rb').read()
# find embedded ELFs
p=0
while True:
    p=img.find(b'\x7fELF',p)
    if p<0: break
    if img[p+4]==2 and img[p+5]==1:
        mach=struct.unpack_from('<H',img,p+18)[0]
        e_entry,e_phoff,e_shoff=struct.unpack_from('<QQQ',img,p+24)
        phentsize,phnum,shentsize,shnum,shstrndx=struct.unpack_from('<HHHHH',img,p+54)
        print('ELF at',hex(p),'mach',mach,'entry',hex(e_entry),'phnum',phnum,'shoff',hex(e_shoff),'shnum',shnum)
        for i in range(phnum):
            t,fl,off,va,pa,fs,ms,al=struct.unpack_from('<IIQQQQQQ',img,p+e_phoff+i*phentsize)
            print('   PH type',t,'flags',fl,'off',hex(off),'va',hex(va),'pa',hex(pa),'fsz',hex(fs),'msz',hex(ms))
    p+=4
