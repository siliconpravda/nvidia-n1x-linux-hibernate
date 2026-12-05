import sys,struct,os
img=open(sys.argv[1],'rb').read(); pre=sys.argv[2]
offs=[]
p=0
while True:
    p=img.find(b'\x7fELF\x02\x01',p)
    if p<0: break
    offs.append(p); p+=4
offs.append(len(img))
open(pre+'_head.bin','wb').write(img[:offs[0]])
for i in range(len(offs)-1):
    open('%s_elf%02d_%x.elf'%(pre,i,offs[i]),'wb').write(img[offs[i]:offs[i+1]])
