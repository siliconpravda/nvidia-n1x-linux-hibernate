#!/usr/bin/python3 -I
"""Read the persistent hibdbg kernel logs from /hibdbg.img (O_DIRECT copy, bypasses stale page cache).
usage: hibdbg-read.py [--list] [--slot N | --epoch E | --last K] [--out DIR] [--img /hibdbg.img]"""
import argparse, os, struct, subprocess, sys, tempfile, time
ap = argparse.ArgumentParser()
ap.add_argument('--img', default='/hibdbg.img'); ap.add_argument('--slots', type=int, default=8)
ap.add_argument('--list', action='store_true'); ap.add_argument('--slot', type=int)
ap.add_argument('--epoch', type=int); ap.add_argument('--last', type=int)
ap.add_argument('--out'); ap.add_argument('--tail', type=int, default=0)
a = ap.parse_args()
with tempfile.TemporaryDirectory() as td:
    cp = os.path.join(td, 'img')
    subprocess.run(['dd', f'if={a.img}', f'of={cp}', 'bs=1M', 'iflag=direct', 'status=none'], check=True)
    data = open(cp, 'rb').read()
per = len(data) // 4096 // a.slots
slots = []
for s in range(a.slots):
    b = data[s*per*4096:(s*per+1)*4096]
    if b[:8] != b'HIBDBG01': continue
    ver, slot, epoch, head, cap, rest, fl, rs, bns = struct.unpack_from('<IIQQQIIQQ', b, 8)
    off = 8 + struct.calcsize('<IIQQQIIQQ')
    rel = b[off:off+65].split(b'\0')[0].decode(errors='replace')
    st = b[off+65:off+128].split(b'\0')[0].decode(errors='replace')
    note = b[off+128:off+320].split(b'\0')[0].decode(errors='replace')
    if epoch == 0: continue
    area = data[(s*per+1)*4096:(s*per+per)*4096]
    if head <= cap: text = area[:head]
    else:
        p = head % cap; text = area[p:] + area[:p]
    slots.append(dict(slot=slot, epoch=epoch, head=head, cap=cap, restores=rest, flushes=fl,
                      when=time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(rs)), up=bns/1e9,
                      rel=rel, state=st, note=note, wrapped=head > cap, text=text.decode(errors='replace')))
slots.sort(key=lambda x: x['epoch'])
def kind(t):
    k = []
    if 'PM: Image not found' in t: k.append('no-image')
    if 'PM: hibernation: Image loading' in t or 'Loading hibernation image' in t or 'PM: Loading' in t: k.append('RESUME-LOADER')
    if 'hibernation entry' in t: k.append('hibernated')
    if 'restored kernel continues' in t: k.append('RESTORED')
    if 'image flushed to disk' in t: k.append('image-flushed')
    return ','.join(k) or 'boot'
for x in slots: x['kind'] = kind(x['text'])
if a.list or (a.slot is None and a.epoch is None and a.last is None):
    for x in slots:
        print(f"epoch {x['epoch']:4} slot {x['slot']} last-write {x['when']} up {x['up']:8.1f}s "
              f"state={x['state']:<11} restores={x['restores']} {x['head']>>10} KiB{' (wrapped)' if x['wrapped'] else ''} [{x['kind']}]")
    if not a.out: sys.exit(0)
sel = slots
if a.slot is not None: sel = [x for x in slots if x['slot'] == a.slot]
if a.epoch is not None: sel = [x for x in slots if x['epoch'] == a.epoch]
if a.last: sel = slots[-a.last:]
for x in sel:
    hdr = f"===== hibdbg epoch {x['epoch']} slot {x['slot']} kernel {x['rel']} last-write {x['when']} state={x['state']} restores={x['restores']} [{x['kind']}]\n"
    body = x['text']
    if a.tail: body = '\n'.join(body.splitlines()[-a.tail:]) + '\n'
    if a.out:
        os.makedirs(a.out, exist_ok=True)
        open(os.path.join(a.out, f"epoch{x['epoch']:04}-slot{x['slot']}.log"), 'w').write(hdr + x['text'])
    else:
        sys.stdout.write(hdr + body)
