import sys,struct
d=open(sys.argv[1],'rb').read(); cmd=int(sys.argv[2],16)
p=0
pat=struct.pack('<I',cmd)
while True:
    p=d.find(pat,p)
    if p<0: break
    if p%4==0:
        ctx=d[p-32:p+32]
        q=[hex(x) for x in struct.unpack_from('<8Q',d,p-32+ (0))]
        print(hex(p),q)
    p+=4
