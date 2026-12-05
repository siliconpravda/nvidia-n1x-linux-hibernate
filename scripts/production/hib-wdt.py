#!/usr/bin/python3 -I
"""Hardware watchdog (sbsa_gwdt, /dev/watchdog0) guard for hibernate tests.
  arm SECONDS : start the watchdog with a SECONDS virtual timeout, ping once, close
                WITHOUT the magic 'V' -> it keeps running; the kernel's watchdog worker
                keeps the hardware fed until SECONDS after this call, then the board resets.
                With sbsa_gwdt keep_in_hibernate=1 this also covers the hibernate entry,
                the image write and the restored kernel (a wedged kernel resets sooner).
  disarm      : open, write 'V', close -> stopped.
  status      : print sysfs state."""
import fcntl, os, struct, sys

DEV = '/dev/watchdog0'
SYS = '/sys/class/watchdog/watchdog0'
WDIOC_SETTIMEOUT = 0xC0045706  # _IOWR('W', 6, int)
WDIOC_KEEPALIVE = 0x80045705   # _IOR('W', 5, int)


def rd(n):
    try:
        return open(os.path.join(SYS, n)).read().strip()
    except OSError as e:
        return f'? ({e.strerror})'


def status():
    keep = '?'
    try:
        keep = open('/sys/module/sbsa_gwdt/parameters/keep_in_hibernate').read().strip()
    except OSError:
        pass
    print(f"state={rd('state')} timeout={rd('timeout')} timeleft={rd('timeleft')} "
          f"bootstatus={rd('bootstatus')} keep_in_hibernate={keep}")


def arm(sec):
    fd = os.open(DEV, os.O_WRONLY)
    try:
        buf = bytearray(struct.pack('i', sec))
        fcntl.ioctl(fd, WDIOC_SETTIMEOUT, buf, True)
        got = struct.unpack('i', buf)[0]
        fcntl.ioctl(fd, WDIOC_KEEPALIVE, bytearray(4), True)
        print(f'armed: timeout {got}s (reset unless disarmed by then)')
    finally:
        os.close(fd)  # no magic close: keeps running


def disarm():
    fd = os.open(DEV, os.O_WRONLY)
    try:
        os.write(fd, b'V')
    finally:
        os.close(fd)
    print('disarmed')


if __name__ == '__main__':
    if len(sys.argv) < 2:
        print(__doc__); sys.exit(2)
    c = sys.argv[1]
    if c == 'arm':
        arm(int(sys.argv[2]))
    elif c == 'disarm':
        disarm()
    elif c == 'status':
        pass
    else:
        print(__doc__); sys.exit(2)
    status()
