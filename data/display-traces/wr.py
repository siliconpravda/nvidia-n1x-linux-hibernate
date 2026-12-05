# GPU BAR0 register WRITE (live experiments in an already-stuck display state only): sudo python3 wr.py ADDR VALUE
import mmap,os,struct,sys
a=int(sys.argv[1],16); v=int(sys.argv[2],16)
f=os.open('/sys/bus/pci/devices/000f:01:00.0/resource0',os.O_RDWR)
b=a&~0xfff
m=mmap.mmap(f,4096,mmap.MAP_SHARED,mmap.PROT_READ|mmap.PROT_WRITE,offset=b)
o=struct.unpack_from('<I',m,a-b)[0]
struct.pack_into('<I',m,a-b,v)
n=struct.unpack_from('<I',m,a-b)[0]
print('%08x: %08x -> write %08x -> reads %08x'%(a,o,v,n))
