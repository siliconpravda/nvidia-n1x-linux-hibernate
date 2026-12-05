import sys,re,struct,math,collections,hashlib
src,name,out=sys.argv[1:4]
t=open(src).read()
m=re.search(r'// DATA SIZE \(bytes\): (\d+)\s*\n(?://.*\n)*\s*\n?static BINDATA_CONST[^\n]*'+re.escape(name)+r'_data\[\] =\s*\{(.*?)\};',t,re.S)
size=int(m.group(1)); vals=[int(x,16) for x in re.findall(r'0x[0-9a-fA-F]+',m.group(2))]
b=b''.join(struct.pack('<Q',v) for v in vals)[:size]
open(out,'wb').write(b)
print(out,size,hashlib.sha1(b).hexdigest())
for o in range(0,len(b),0x4000):
    c=b[o:o+0x4000]; cnt=collections.Counter(c); e=-sum(v/len(c)*math.log2(v/len(c)) for v in cnt.values())
    print(' ',hex(o),round(e,2),c[:24].hex())
