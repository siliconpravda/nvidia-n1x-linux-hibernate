#!/usr/bin/python3 -I
# Read-only probe of the Surface Laptop Ultra keyboard (HID 045E:0CC7) backlight reports.
# Only GET_FEATURE ioctls and passive reads; it writes nothing to the keyboard.
#   sudo python3 probe-kbd-backlight.py          one snapshot
#   sudo python3 probe-kbd-backlight.py --watch  snapshot every second for 30 s
#                                                (press F5 a few times meanwhile)
import array, fcntl, os, sys, time

def IOC(d, t, nr, size): return (d << 30) | (size << 16) | (ord(t) << 8) | nr
def GFEATURE(n): return IOC(3, 'H', 0x07, n)

def find():
    for n in sorted(os.listdir("/sys/class/hidraw")):
        ue = open(f"/sys/class/hidraw/{n}/device/uevent").read()
        if "0000045E:00000CC7" in ue.upper():
            return "/dev/" + n
    sys.exit("keyboard hidraw not found")

def feat(fd, rid, n=16):
    buf = array.array('B', [rid] + [0] * (n - 1))
    try:
        got = fcntl.ioctl(fd, GFEATURE(n), buf, True)
    except OSError as e:
        return f"error {e.errno} ({e.strerror})"
    return " ".join(f"{b:02x}" for b in buf[:got if isinstance(got, int) and got > 0 else n])

SIZES = {}
def feat_any(fd, rid):
    # i2c-hid rejects a GET_FEATURE whose length differs from the report size,
    # so find the length that works once and reuse it
    if rid in SIZES:
        return feat(fd, rid, SIZES[rid])
    last = None
    for n in range(2, 65):
        v = feat(fd, rid, n)
        if not v.startswith("error"):
            SIZES[rid] = n
            return v
        last = v
    return last

def snap(fd):
    return {r: feat_any(fd, r) for r in (0xD4, 0xD5, 0xD6)}

dev = find()
fd = os.open(dev, os.O_RDONLY | os.O_NONBLOCK)
print("device", dev)
prev = None
end = time.time() + (30 if "--watch" in sys.argv else 0)
while True:
    s = snap(fd)
    if s != prev:
        print(time.strftime("%T"), "  ".join(f"F{r:02X}: {v}" for r, v in s.items()), flush=True)
        prev = s
    if time.time() >= end:
        break
    time.sleep(1)
