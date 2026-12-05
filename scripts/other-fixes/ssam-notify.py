#!/usr/bin/python3 -I
# Send Surface Aggregator (SAM/EC) power-state notifications through
# /dev/surface/aggregator (module surface_aggregator_cdev).
#
#   sudo python3 ssam-notify.py wake     d0-entry + display-on (what resume sends)
#   sudo python3 ssam-notify.py display-on | display-off | d0-entry | d0-exit
#
# display-off turns the keyboard backlight off on devices with an integrated
# keyboard; display-on turns it back on. If a resume never completes, the EC can
# be left in the display-off state.
import array, fcntl, os, struct, subprocess, sys

CMDS = {"display-off": 0x15, "display-on": 0x16, "d0-exit": 0x33, "d0-entry": 0x34}
TC_SAM, TID_SAM = 0x01, 0x01
HAS_RESPONSE = 0x01
REQ_FMT = "<BBBBHh QH6x QH6x"          # struct ssam_cdev_request (packed, 40 bytes)
SIZE = struct.calcsize(REQ_FMT)
SSAM_CDEV_REQUEST = (3 << 30) | (SIZE << 16) | (0xA5 << 8) | 1   # _IOWR(0xA5, 1, ...)


def request(fd, cid):
    resp = array.array("B", bytes(8))
    raddr, _ = resp.buffer_info()
    buf = bytearray(struct.pack(REQ_FMT, TC_SAM, TID_SAM, cid, 0, HAS_RESPONSE, 0,
                                0, 0, raddr, len(resp)))
    fcntl.ioctl(fd, SSAM_CDEV_REQUEST, buf, True)
    f = struct.unpack(REQ_FMT, bytes(buf))
    status, rlen = f[5], f[9]
    return status, bytes(resp[:rlen])


def main():
    names = sys.argv[1:] or ["wake"]
    seq = []
    for n in names:
        seq += ["d0-entry", "display-on"] if n == "wake" else [n]
    if any(n not in CMDS for n in seq):
        sys.exit("usage: ssam-notify.py wake|" + "|".join(CMDS))
    if not os.path.exists("/dev/surface/aggregator"):
        subprocess.run(["modprobe", "surface_aggregator_cdev"], check=False)
    fd = os.open("/dev/surface/aggregator", os.O_RDWR)
    rc = 0
    for n in seq:
        status, resp = request(fd, CMDS[n])
        print(f"{n}: status {status} response {resp.hex() or '-'}")
        rc |= status != 0
    return rc


if __name__ == "__main__":
    sys.exit(main())
