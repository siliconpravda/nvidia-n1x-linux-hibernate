# read-only GPU BAR0 register dump: sudo python3 rr.py ADDR[:NWORDS] ...
import mmap,os,struct,sys
f=os.open('/sys/bus/pci/devices/000f:01:00.0/resource0',os.O_RDONLY)
for s in sys.argv[1:]:
    a,n=(s.split(':')+['1'])[:2]; a=int(a,16); n=int(n)
    i=0
    while i<n:
        b=(a+4*i)&~0xfff
        m=mmap.mmap(f,4096,mmap.MAP_SHARED,mmap.PROT_READ,offset=b)
        while i<n and ((a+4*i)&~0xfff)==b:
            print('%08x: %08x'%(a+4*i,struct.unpack_from('<I',m,a+4*i-b)[0])); i+=1
        m.close()
