import sys,struct
f=sys.argv[1]; d=open(f,'rb').read()
lo,hi=0xffffffff92fff000,0xffffffff93020000
run=[];start=0
for o in range(0,len(d)-7,8):
    v=struct.unpack_from('<Q',d,o)[0]
    if lo<=v<hi or v==0 and run:
        if not run: start=o
        run.append(v)
    else:
        if sum(1 for x in run if x)>=12: print(hex(start),len(run),[hex(x&0xffffffff) for x in run[:48]])
        run=[]
