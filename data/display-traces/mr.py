# read-only /dev/mem dump: mr.py BASE NWORDS
import mmap,os,struct,sys
a=int(sys.argv[1],16); n=int(sys.argv[2])
f=os.open('/dev/mem',os.O_RDONLY|os.O_SYNC)
m=mmap.mmap(f,4096,mmap.MAP_SHARED,mmap.PROT_READ,offset=a&~0xfff)
for i in range(n):
    print('%08x: %08x'%(a+4*i,struct.unpack_from('<I',m,(a&0xfff)+4*i)[0]))
