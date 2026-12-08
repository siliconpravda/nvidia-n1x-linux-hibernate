#!/usr/bin/env python3
"""surface-ultra-brightness - sets the brightness of the Surface Laptop Ultra's built-in screen.

Why this exists
    The NVIDIA driver registers a backlight only when a firmware brightness query succeeds. On
    this laptop that query fails, so there is no /sys/class/backlight device, no slider and no
    reaction to the brightness keys. The panel (a mini-LED eDP 1.5 panel) is dimmed through
    DisplayPort AUX registers instead: when bit 7 of DPCD 0x721 is set it is in "panel luminance
    control" mode and takes its target luminance, in 1/1000 nit, from DPCD 0x734..0x736 (three
    bytes, lowest first). The NVIDIA driver lets a program do AUX transfers through its resource
    manager (control 0x731341 on the display object). Found and first used on this laptop by
    teo-casares (n1x-edp-backlight in his Omarchy write-up); this is an independent
    implementation of the same method that adds a real backlight device for the desktop.

What it does
    1. Opens the NVIDIA resource manager and finds the built-in display.
    2. Checks that the panel is in luminance-control mode and reads its level.
    3. Loads the small kernel module suf_backlight, which gives the desktop a brightness device
       (/sys/class/backlight/surface_ultra_panel, 0..100). GNOME then shows its slider and the
       brightness keys work.
    4. Waits for changes of that device and writes the matching luminance to the panel
       (perceptual curve: nits = min + (max - min) * (value/100)^2).
    5. Every few seconds it reads the level back and writes it again if the panel lost it
       (it does after sleep).

It never changes anything else in the driver. Python standard library only.
"""
import ctypes
import fcntl
import json
import math
import os
import select
import signal
import socket
import stat
import struct
import subprocess
import sys
import time

PROG = "surface-ultra-brightness"
VERSION = "1.0"
T = os.environ.get("SUF_TEST_ROOT", "")
NVCTL = os.environ.get("SUF_NVCTL", "/dev/nvidiactl")
NVDEV = os.environ.get("SUF_NVDEV", "/dev/nvidia0")
BL_NAME = "surface_ultra_panel"
BL_DIR = T + "/sys/class/backlight/" + BL_NAME
RUN_DIR = T + "/run/surface-ultra-fixes"
VAR_DIR = T + "/var/lib/surface-ultra-fixes"
CONF = T + "/etc/default/surface-ultra-fixes"
STATUS = RUN_DIR + "/brightness.json"
GUARD = VAR_DIR + "/brightness.guard"
DISABLED = VAR_DIR + "/brightness.disabled"
LAST = VAR_DIR + "/brightness.last"
KMOD_DIR = VAR_DIR + "/kmod"
MODULE = "suf_backlight"


def _env_float(name, default):
    try:
        return float(os.environ.get(name, default))
    except ValueError:
        return float(default)


# only the self-tests change these
POLL_CAP = _env_float("SUF_TEST_POLL_S", "30")
SLEEP_SCALE = _env_float("SUF_TEST_SLEEP_SCALE", "1")
SETTLE_S = _env_float("SUF_TEST_SETTLE_S", "10")
GRACE_S = _env_float("SUF_TEST_GRACE_S", "5")
NODE_WAIT_S = _env_float("SUF_TEST_NODE_WAIT_S", "3")

# NVIDIA resource manager: ioctl numbers, classes and controls (from NVIDIA's open headers)
NV_ESC_RM_FREE, NV_ESC_RM_CONTROL, NV_ESC_RM_ALLOC = 0x29, 0x2A, 0x2B
NV_ESC_REGISTER_FD, NV_ESC_ATTACH_GPUS_TO_FD = 201, 212
NV01_ROOT_CLIENT, NV01_DEVICE_0, NV20_SUBDEVICE_0, NV04_DISPLAY_COMMON = 0x41, 0x80, 0x2080, 0x73
CTRL_GPU_GET_ATTACHED_IDS = 0x201
CTRL_SYSTEM_GET_INTERNAL_DISPLAYS = 0x730116
CTRL_DP_AUXCH_CTRL = 0x731341
FMT_ALLOC = "<4IQQ4I"       # NVOS64_PARAMETERS, 48 bytes
FMT_CONTROL = "<4IQ2I"      # NVOS54_PARAMETERS, 32 bytes
FMT_FREE = "<4I"            # NVOS00_PARAMETERS, 16 bytes
FMT_AUX_HEAD = "<IIB3xII"   # NV0073_CTRL_DP_AUXCH_CTRL_PARAMS up to data[] (offset 20)
AUX_DATA_OFF, AUX_TAIL_OFF, AUX_SIZE = 20, 36, 48
AUX_READ, AUX_WRITE = (1 << 3) | 1, (1 << 3) | 0     # bit 3: native AUX; bits 1:0: 1 read, 0 write
NV_STATUS = {
    0x03: "BUSY_RETRY", 0x0F: "GPU_IS_LOST", 0x10: "GPU_IN_FULLCHIP_RESET", 0x11: "GPU_NOT_FULL_POWER",
    0x1B: "INSUFFICIENT_PERMISSIONS", 0x1F: "INVALID_ARGUMENT", 0x22: "INVALID_CLASS",
    0x23: "INVALID_CLIENT", 0x24: "INVALID_COMMAND", 0x26: "INVALID_DEVICE",
    0x33: "INVALID_OBJECT_HANDLE", 0x36: "INVALID_OBJECT_PARENT", 0x3A: "INVALID_PARAM_STRUCT",
    0x3B: "INVALID_PARAMETER", 0x3F: "INVALID_REQUEST", 0x40: "INVALID_STATE", 0x51: "NO_MEMORY",
    0x55: "NOT_READY", 0x56: "NOT_SUPPORTED", 0x57: "OBJECT_NOT_FOUND", 0x59: "OPERATING_SYSTEM",
    0x62: "RESET_REQUIRED", 0x65: "TIMEOUT", 0xFFFF: "GENERIC",
}
AUX_REPLY = {0: "ACK", 1: "NACK", 2: "DEFER", 3: "TIMEOUT", 4: "I2C NACK", 8: "I2C DEFER",
             0xFFFFFFFF: "INVALID ARGUMENT"}

# eDP registers (DisplayPort DPCD)
DPCD_EDP_REV = 0x700
DPCD_EDP_CAP2 = 0x703                # bit 4: panel luminance control capable
DPCD_BL_MODE = 0x721                 # bit 7: panel luminance control enabled
DPCD_LUMINANCE = 0x734               # target luminance, 1/1000 nit, 3 bytes, lowest first
LUMINANCE_MODE = 0x80


def now():
    return time.monotonic()


def log(msg):
    sys.stderr.write("%s\n" % msg)
    sys.stderr.flush()


def read_text(path, default=None):
    try:
        with open(path, "r", encoding="ascii", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return default


def write_atomic(path, text):
    tmp = path + ".tmp"
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(tmp, "w", encoding="ascii") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def boot_id():
    return read_text(T + "/proc/sys/kernel/random/boot_id", "unknown")


def kernel_release():
    return os.environ.get("SUF_FAKE_KREL") or os.uname().release


class Config:
    """Settings from /etc/default/surface-ultra-fixes (BRIGHT_* keys)."""

    def __init__(self):
        self.min_nits = 3.0          # lowest level the panel takes
        self.max_nits = 1000.0       # level at 100 %
        self.steps = 100             # highest value of the brightness device
        self.verify_s = 5.0          # how often the level is read back
        self.set_mode = False        # switch the panel to luminance mode when it is not in it
        self.load()

    def load(self):
        raw = {}
        for line in (read_text(CONF, "") or "").splitlines():
            line = line.strip()
            if line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            raw[k.strip()] = v.strip().strip('"').strip("'")

        def num(key, cur, lo, hi):
            try:
                v = float(raw[key])
            except (KeyError, ValueError):
                return cur
            return v if lo <= v <= hi else cur

        self.min_nits = num("BRIGHT_MIN_NITS", self.min_nits, 0.5, 200.0)
        self.max_nits = num("BRIGHT_MAX_NITS", self.max_nits, 50.0, 2000.0)
        if self.max_nits <= self.min_nits:
            self.min_nits, self.max_nits = 3.0, 1000.0
        self.steps = int(num("BRIGHT_STEPS", self.steps, 10, 65535))
        self.verify_s = num("BRIGHT_VERIFY_S", self.verify_s, 1.0, 600.0)
        self.set_mode = raw.get("BRIGHT_SET_MODE", "0") == "1"


def to_mnits(value, vmax, cfg):
    """Device value -> millinits: min + (max - min) * (value/vmax)^2. The square makes equal
    steps of the slider look equal, and every step above zero is a little brighter."""
    p = max(0.0, min(1.0, float(value) / float(vmax)))
    return int(round((cfg.min_nits + (cfg.max_nits - cfg.min_nits) * p * p) * 1000.0))


def to_value(mnits, vmax, cfg):
    span = cfg.max_nits - cfg.min_nits
    p = math.sqrt(max(0.0, min(1.0, (mnits / 1000.0 - cfg.min_nits) / span)))
    return max(1, min(vmax, int(round(p * vmax))))


class RmError(Exception):
    def __init__(self, what, status=None, err=None):
        self.what, self.status, self.err = what, status, err
        if status is not None:
            text = "%s: driver status 0x%x (%s)" % (what, status, NV_STATUS.get(status, "?"))
        elif err is not None:
            text = "%s: %s" % (what, os.strerror(err))
        else:
            text = what
        Exception.__init__(self, text)


def _ioc(nr, size):
    return (3 << 30) | (size << 16) | (ord("F") << 8) | nr


class Rm:
    """A minimal client of the NVIDIA resource manager: just enough for DisplayPort AUX."""
    H_DEVICE, H_SUBDEVICE, H_DISPLAY = 0x5F0D0001, 0x5F0D0002, 0x5F0D0003

    def __init__(self):
        self.ctl = -1
        self.dev = -1
        self.client = 0
        self.gpu_ids = []
        self.display_id = 0
        self.notes = []

    def _call(self, fd, nr, buf):
        try:
            fcntl.ioctl(fd, _ioc(nr, len(buf)), buf, True)
        except OSError as e:
            raise RmError("ioctl 0x%x" % nr, err=e.errno)

    def alloc(self, parent, new, cls, params=None):
        addr, size, keep = 0, 0, None
        if params is not None:
            keep = ctypes.create_string_buffer(bytes(params), len(params))
            addr, size = ctypes.addressof(keep), len(params)
        req = bytearray(struct.pack(FMT_ALLOC, self.client, parent, new, cls, addr, 0, size, 0, 0, 0))
        self._call(self.ctl, NV_ESC_RM_ALLOC, req)
        f = struct.unpack(FMT_ALLOC, req)
        if f[8]:
            raise RmError("create object of class 0x%x" % cls, status=f[8])
        del keep
        return f[2]

    def control(self, obj, cmd, params):
        ref = (ctypes.c_char * len(params)).from_buffer(params)
        req = bytearray(struct.pack(FMT_CONTROL, self.client, obj, cmd, 0, ctypes.addressof(ref),
                                    len(params), 0))
        try:
            self._call(self.ctl, NV_ESC_RM_CONTROL, req)
        finally:
            del ref
        status = struct.unpack(FMT_CONTROL, req)[6]
        if status:
            raise RmError("control 0x%x" % cmd, status=status)
        return params

    def open(self):
        try:
            self.ctl = os.open(NVCTL, os.O_RDWR | os.O_CLOEXEC)
        except OSError as e:
            raise RmError("open %s" % NVCTL, err=e.errno)
        self.client = 0
        self.client = self.alloc(0, 0, NV01_ROOT_CLIENT)
        if not self.client:
            raise RmError("the driver returned no client handle")
        ids = struct.unpack("<32I", self.control(self.client, CTRL_GPU_GET_ATTACHED_IDS, bytearray(128)))
        self.gpu_ids = [i for i in ids if i not in (0, 0xFFFFFFFF)]
        if not self.gpu_ids:
            raise RmError("the driver has no GPU attached (is the display running on it?)")
        self._call(self.ctl, NV_ESC_ATTACH_GPUS_TO_FD,
                   bytearray(struct.pack("<%dI" % len(self.gpu_ids), *self.gpu_ids)))
        try:
            self.dev = os.open(NVDEV, os.O_RDWR | os.O_CLOEXEC)
            self._call(self.dev, NV_ESC_REGISTER_FD, bytearray(struct.pack("<i", self.ctl)))
        except (OSError, RmError) as e:
            self.notes.append("device file %s: %s" % (NVDEV, e))
        self.alloc(self.client, self.H_DEVICE, NV01_DEVICE_0, bytes(56))
        self.alloc(self.H_DEVICE, self.H_SUBDEVICE, NV20_SUBDEVICE_0, struct.pack("<I", 0))
        self.alloc(self.H_DEVICE, self.H_DISPLAY, NV04_DISPLAY_COMMON)
        r = struct.unpack("<3I", self.control(self.H_DISPLAY, CTRL_SYSTEM_GET_INTERNAL_DISPLAYS, bytearray(12)))
        mask = r[2] or r[1]
        if not mask:
            raise RmError("the driver reports no built-in display")
        self.display_id = mask & -mask
        return self

    def close(self):
        if self.ctl >= 0 and self.client:
            try:
                self._call(self.ctl, NV_ESC_RM_FREE,
                           bytearray(struct.pack(FMT_FREE, self.client, 0, self.client, 0)))
            except RmError:
                pass
        for fd in (self.dev, self.ctl):
            if fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass
        self.ctl = self.dev = -1
        self.client = 0

    def aux(self, write, addr, data=b"", count=1):
        n = len(data) if write else count
        if not 1 <= n <= 16:
            raise RmError("AUX transfer of %d bytes" % n)
        p = bytearray(AUX_SIZE)
        struct.pack_into(FMT_AUX_HEAD, p, 0, 0, self.display_id, 0, AUX_WRITE if write else AUX_READ, addr)
        if write:
            p[AUX_DATA_OFF:AUX_DATA_OFF + n] = data
        struct.pack_into("<III", p, AUX_TAIL_OFF, n - 1, 0, 0)
        self.control(self.H_DISPLAY, CTRL_DP_AUXCH_CTRL, p)
        done, reply, _ = struct.unpack_from("<III", p, AUX_TAIL_OFF)
        what = "AUX %s 0x%03x" % ("write" if write else "read", addr)
        if reply != 0:
            raise RmError("%s: panel answered %s" % (what, AUX_REPLY.get(reply, "0x%x" % reply)))
        if done != n:
            raise RmError("%s: %d of %d bytes" % (what, done, n))
        return bytes(p[AUX_DATA_OFF:AUX_DATA_OFF + n])

    def read_byte(self, addr):
        return self.aux(False, addr)[0]

    def read_mnits(self):
        b = [self.read_byte(DPCD_LUMINANCE + i) for i in range(3)]
        return b[0] | (b[1] << 8) | (b[2] << 16)

    def write_mnits(self, mnits):
        mnits = max(0, min(0xFFFFFF, int(mnits)))
        self.aux(True, DPCD_LUMINANCE, bytes((mnits & 0xFF, (mnits >> 8) & 0xFF, (mnits >> 16) & 0xFF)))


def close_enough(have, want):
    """Panels may round the level; treat small differences as equal."""
    return abs(have - want) <= max(500, want // 50)


def sd_notify(msg):
    addr = os.environ.get("NOTIFY_SOCKET")
    if not addr:
        return
    if addr[0] == "@":
        addr = "\0" + addr[1:]
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        s.connect(addr)
        s.sendall(msg.encode("ascii"))
        s.close()
    except OSError:
        pass


def bl_value():
    v = read_text(BL_DIR + "/brightness")
    try:
        return int(v)
    except (TypeError, ValueError):
        return None


def bl_max():
    v = read_text(BL_DIR + "/max_brightness")
    try:
        return max(1, int(v))
    except (TypeError, ValueError):
        return None


def driver_loaded():
    return os.path.isdir(T + "/sys/module/nvidia")


def make_nodes():
    """Create the NVIDIA device files. The driver registers major 195 but leaves the files in /dev
    to user space (normally a udev rule creates them a moment after the driver loads)."""
    for path, minor in ((NVCTL, 255), (NVDEV, 0)):
        if not os.path.exists(path):
            os.mknod(path, 0o666 | stat.S_IFCHR, os.makedev(195, minor))
            os.chmod(path, 0o666)


def module_file():
    return "%s/%s/%s.ko" % (KMOD_DIR, kernel_release(), MODULE)


class Guard:
    """Remembers a start-up that never settled. Before this service touches the NVIDIA driver it
    leaves a note on disk and removes it once things have run for a few seconds (or the driver
    answered with a clean error). A note left over from an earlier start means that start ended
    in a reset, a hang or a power cut at that very moment: the brightness fix then switches
    itself off until the main script is run again."""

    def __init__(self):
        self.armed = False

    @staticmethod
    def check():
        """Returns None to go on, or a text saying why the service stays off."""
        if os.path.exists(DISABLED):
            return "switched off: " + (read_text(DISABLED, "") or "no reason recorded")
        note = read_text(GUARD, "") or ""
        if note and note != boot_id():
            write_atomic(DISABLED, "an earlier start ended while the brightness service was talking to "
                         "the NVIDIA driver (noticed %s)\n" % time.strftime("%F %T"))
            try:
                os.unlink(GUARD)
            except OSError:
                pass
            return "switched off: " + read_text(DISABLED, "")
        return None

    def arm(self):
        if not self.armed:
            try:
                write_atomic(GUARD, boot_id() + "\n")
            except OSError:
                pass
            self.armed = True

    def settle(self):
        if self.armed:
            try:
                os.unlink(GUARD)
            except OSError:
                pass
            self.armed = False


class Daemon:
    def __init__(self):
        self.cfg = Config()
        self.rm = None
        self.guard = Guard()
        self.stop = False
        self.reload = False
        self.ready_sent = False
        self.st = {"version": VERSION, "state": "starting", "reason": "", "since": time.strftime("%F %T")}
        self.target = None            # device value
        self.want = None              # millinits
        self.reapplied = 0
        self.errors = 0
        self.bad_verifies = 0
        self.accept = {}              # want -> level the panel settles on instead
        self.last_verify = 0.0
        self.verify_at = None
        self.settle_at = None
        self.last_status = 0.0
        self.saved = None             # value last written to the "last level" file
        self.silent = 0               # AUX transfers in a row the panel did not answer
        self.suspend_base = self._suspended()

    @staticmethod
    def _suspended():
        try:
            return time.clock_gettime(time.CLOCK_BOOTTIME) - time.clock_gettime(time.CLOCK_MONOTONIC)
        except (AttributeError, OSError):
            return 0.0

    def status(self, state=None, reason=None, force=False):
        changed = False
        if state is not None and state != self.st.get("state"):
            self.st["state"], changed = state, True
            self.st["since"] = time.strftime("%F %T")
        if reason is not None and reason != self.st.get("reason"):
            self.st["reason"], changed = reason, True
        if changed:
            log("state: %s%s" % (self.st["state"], (" - " + self.st["reason"]) if self.st["reason"] else ""))
        if changed or force or now() - self.last_status > 60:
            self.st.update({"target": self.target, "want_mnits": self.want, "reapplied": self.reapplied,
                            "errors": self.errors, "updated": time.strftime("%F %T"),
                            "device": os.path.isdir(BL_DIR)})
            try:
                write_atomic(STATUS, json.dumps(self.st, sort_keys=True) + "\n")
            except OSError:
                pass
            self.last_status = now()

    def ready(self):
        if not self.ready_sent:
            sd_notify("READY=1")
            self.ready_sent = True

    def sleep(self, seconds):
        end = now() + seconds * SLEEP_SCALE
        while not self.stop and now() < end:
            time.sleep(min(0.5, max(0.0, end - now())))

    def drop_rm(self):
        if self.rm is not None:
            self.rm.close()
            self.rm = None

    def connect(self):
        """Open the driver and check the panel. Returns the panel's level in millinits."""
        rm = Rm()
        try:
            rm.open()
            mode = rm.read_byte(DPCD_BL_MODE)
            self.st["dpcd_721"] = "0x%02x" % mode
            if not mode & LUMINANCE_MODE:
                if not self.cfg.set_mode:
                    raise RmError("the panel is not in luminance-control mode (DPCD 0x721 = 0x%02x)" % mode)
                rm.aux(True, DPCD_BL_MODE, bytes((mode | LUMINANCE_MODE,)))
                mode = rm.read_byte(DPCD_BL_MODE)
                self.st["dpcd_721"] = "0x%02x (set by this service)" % mode
                if not mode & LUMINANCE_MODE:
                    raise RmError("the panel did not accept luminance-control mode (DPCD 0x721 = 0x%02x)" % mode)
            level = rm.read_mnits()
        except RmError:
            rm.close()
            raise
        self.rm = rm
        self.st["display_id"] = "0x%x" % rm.display_id
        self.st["gpu_ids"] = ["0x%x" % i for i in rm.gpu_ids]
        if rm.notes:
            self.st["notes"] = rm.notes
        return level

    def ensure_device(self, level):
        """Load the kernel module that gives the desktop a brightness device."""
        if os.path.isdir(BL_DIR):
            return True
        path = module_file()
        if not os.path.isfile(path):
            self.status("no-module", "no brightness device module for kernel %s yet (%s)" % (kernel_release(), path))
            return False
        initial = None
        saved = read_text(LAST)
        if saved and saved.isdigit() and 1 <= int(saved) <= self.cfg.steps:
            initial = int(saved)
        if initial is None:
            initial = to_value(level, self.cfg.steps, self.cfg)
        cmd = ["insmod", path, "max=%d" % self.cfg.steps, "initial=%d" % initial]
        try:
            r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=30, check=False)
            out = r.stdout.decode("utf-8", "replace").strip()
            rc = r.returncode
        except (OSError, subprocess.SubprocessError) as e:
            out, rc = str(e), 1
        for _ in range(40):
            if os.path.isdir(BL_DIR):
                break
            time.sleep(0.05)
        if not os.path.isdir(BL_DIR):
            self.status("no-device", "the brightness device module did not load (exit %d): %s" % (rc, out[:300]))
            return False
        log("loaded %s (initial value %d of %d)" % (MODULE, initial, self.cfg.steps))
        return True

    def apply(self, value, vmax):
        """Remember the new value and write its luminance; a short while later it is read back."""
        self.target = value
        self.want = to_mnits(value, vmax, self.cfg)
        self.bad_verifies = 0
        self.verify_at = now() + 0.3
        self.rm.write_mnits(self.want)

    def verify(self):
        """Read the level back; write it again when the panel lost it."""
        self.last_verify = now()
        self.verify_at = None
        if self.want is None:
            return
        # driver 620 may switch the panel back to PWM mode (0x721 bit 7 cleared) while the
        # level registers keep their value: look at the mode on every read-back
        mode = self.rm.read_byte(DPCD_BL_MODE)
        self.st["dpcd_721"] = "0x%02x" % mode
        if not mode & LUMINANCE_MODE and self.cfg.set_mode:
            log("the panel has left luminance-control mode (DPCD 0x721 = 0x%02x): switching it back" % mode)
            self.rm.aux(True, DPCD_BL_MODE, bytes((mode | LUMINANCE_MODE,)))
            self.rm.write_mnits(self.want)
            self.reapplied += 1
        have = self.rm.read_mnits()
        self.st["panel_mnits"] = have
        if self.target != self.saved:
            try:
                write_atomic(LAST, "%d\n" % self.target)
                self.saved = self.target
            except OSError:
                pass
        if close_enough(have, self.want) or self.accept.get(self.want) == have:
            self.bad_verifies = 0
            self.st["verified"] = True
            return
        self.bad_verifies += 1
        self.st["verified"] = False
        if self.bad_verifies == 1:
            # a panel that was reset may also have left luminance mode: look, and note it
            mode = self.rm.read_byte(DPCD_BL_MODE)
            self.st["dpcd_721"] = "0x%02x" % mode
            if not mode & LUMINANCE_MODE:
                log("the panel has left luminance-control mode (DPCD 0x721 = 0x%02x)" % mode)
                if self.cfg.set_mode:
                    self.rm.aux(True, DPCD_BL_MODE, bytes((mode | LUMINANCE_MODE,)))
        if self.bad_verifies >= 3:
            # the panel settles on another level for this request (a limit of its own): accept it
            self.accept[self.want] = have
            log("the panel keeps %d millinits where %d were asked for; accepting that" % (have, self.want))
            return
        self.reapplied += 1
        log("panel is at %d millinits instead of %d: writing the level again" % (have, self.want))
        self.rm.write_mnits(self.want)
        self.verify_at = now() + 0.3

    def panel(self, func, *args):
        """Run one panel operation. A panel that does not answer (screen off, link down) is not
        an error of the driver connection: note it and try again later. Returns True when done."""
        try:
            func(*args)
        except RmError as e:
            if e.err is not None or e.status in (0x0F, 0x23, 0x26, 0x33):
                raise                      # the connection to the driver itself is gone
            self.errors += 1
            self.silent += 1
            if self.silent >= 40:
                raise
            self.last_verify = now()
            self.verify_at = now() + min(60.0, 2.0 * self.silent)
            self.status(reason="the panel does not answer (screen off?): %s" % e)
            return False
        if self.silent:
            self.silent = 0
            self.status(reason="")
        return True

    def serve(self):
        vmax = bl_max()
        fd = os.open(BL_DIR + "/actual_brightness", os.O_RDONLY | os.O_CLOEXEC)
        try:
            os.read(fd, 64)
            value = bl_value()
            if value is None or vmax is None:
                raise RmError("the brightness device cannot be read")
            self.status("running", "")
            self.panel(self.apply, value, vmax)
            self.status(force=True)
            self.ready()
            if self.guard.armed:
                self.settle_at = now() + SETTLE_S
            while not self.stop:
                t = now()
                wake = self.verify_at if self.verify_at is not None else self.last_verify + self.cfg.verify_s
                if self.settle_at is not None:
                    wake = min(wake, self.settle_at)
                try:
                    _, _, ex = select.select([], [], [fd], max(0.05, min(wake - t, POLL_CAP)))
                except InterruptedError:
                    ex = []
                if self.stop:
                    break
                if self.reload:
                    self.reload = False
                    self.cfg.load()
                    self.accept.clear()
                    log("settings read again")
                    ex = [fd]
                if not os.path.isdir(BL_DIR):
                    raise RmError("the brightness device went away")
                if ex:
                    os.lseek(fd, 0, os.SEEK_SET)
                    os.read(fd, 64)
                value = bl_value()
                if value is not None and (value != self.target or self.want != to_mnits(value, vmax, self.cfg)):
                    self.panel(self.apply, value, vmax)
                    self.status(force=True)
                slept = self._suspended()
                if slept - self.suspend_base > 1.0:
                    self.suspend_base = slept
                    log("back from sleep: checking the level")
                    self.verify_at = now()
                t = now()
                due = self.verify_at if self.verify_at is not None else self.last_verify + self.cfg.verify_s
                if t >= due:
                    before = (self.reapplied, self.st.get("verified"), len(self.accept))
                    self.panel(self.verify)
                    self.status(force=before != (self.reapplied, self.st.get("verified"), len(self.accept)))
                if self.settle_at is not None and now() >= self.settle_at:
                    self.guard.settle()
                    self.settle_at = None
        finally:
            os.close(fd)

    def run(self):
        signal.signal(signal.SIGTERM, self._on_term)
        signal.signal(signal.SIGINT, self._on_term)
        signal.signal(signal.SIGHUP, self._on_hup)
        os.makedirs(RUN_DIR, exist_ok=True)
        why = self.guard.check()
        if why:
            self.status("off", why, force=True)
            self.ready()
            return 0
        give_up_ready = now() + GRACE_S
        nodes_since = None
        while not self.stop:
            if not os.path.exists(NVCTL):
                if not driver_loaded():
                    self.status("waiting", "the NVIDIA driver is not loaded", force=True)
                    self.ready()
                    self.sleep(30.0)
                    continue
                # loaded, but its device files are not there yet: give udev a moment, then make them
                if nodes_since is None:
                    nodes_since = now()
                if now() - nodes_since < NODE_WAIT_S:
                    time.sleep(0.1)
                    continue
                try:
                    make_nodes()
                    log("created the NVIDIA device files %s and %s" % (NVCTL, NVDEV))
                except OSError as e:
                    self.status("waiting", "the NVIDIA device file %s is missing and could not be created: %s" % (NVCTL, e),
                                force=True)
                    self.ready()
                    self.sleep(10.0)
                    continue
            self.guard.arm()
            try:
                level = self.connect()
            except RmError as e:
                self.errors += 1
                self.guard.settle()         # the driver answered with a clean error
                self.status("waiting", str(e), force=True)
                if now() < give_up_ready:
                    self.sleep(1.0)         # right after the driver came up: try again quickly
                    continue
                self.ready()                # do not hold up the start of the desktop any longer
                self.sleep(60.0 if "luminance-control mode" in str(e) else 10.0)
                continue
            self.st["panel_mnits"] = level
            if not self.ensure_device(level):
                self.drop_rm()
                self.guard.settle()
                self.ready()
                self.sleep(30.0)
                continue
            try:
                self.serve()
            except (RmError, OSError) as e:
                self.errors += 1
                self.silent = 0
                self.status("waiting", "lost contact: %s" % e, force=True)
                self.drop_rm()
                self.ready()
                self.sleep(5.0)
        self.drop_rm()
        self.guard.settle()                 # an orderly stop is not a failed start
        self.status("stopped", "", force=True)
        return 0

    def _on_term(self, *_):
        self.stop = True

    def _on_hup(self, *_):
        self.reload = True


def cmd_probe():
    """One-shot look at driver and panel; changes nothing. Prints JSON."""
    out = {"version": VERSION, "ok": False, "nvidiactl": os.path.exists(NVCTL)}
    rm = Rm()
    try:
        rm.open()
        out["display_id"] = "0x%x" % rm.display_id
        out["gpu_ids"] = ["0x%x" % i for i in rm.gpu_ids]
        out["notes"] = rm.notes
        reg = {}
        for a in (0x700, 0x701, 0x702, 0x703, 0x704, 0x720, 0x721, 0x722, 0x723, 0x732, 0x733, 0x734, 0x735, 0x736):
            try:
                reg["0x%03x" % a] = "0x%02x" % rm.read_byte(a)
            except RmError as e:
                reg["0x%03x" % a] = str(e)
        out["dpcd"] = reg
        mode = rm.read_byte(DPCD_BL_MODE)
        out["luminance_mode"] = bool(mode & LUMINANCE_MODE)
        out["mnits"] = rm.read_mnits()
        out["ok"] = out["luminance_mode"]
        if not out["ok"]:
            out["error"] = "the panel is not in luminance-control mode (DPCD 0x721 = 0x%02x)" % mode
    except RmError as e:
        out["error"] = str(e)
    finally:
        rm.close()
    print(json.dumps(out, sort_keys=True, indent=1))
    return 0 if out["ok"] else 1


def cmd_set(arg):
    try:
        pct = float(arg)
    except ValueError:
        print("give a number from 1 to 100", file=sys.stderr)
        return 2
    pct = max(1.0, min(100.0, pct))
    vmax = bl_max()
    if vmax is not None:
        value = max(1, int(round(pct / 100.0 * vmax)))
        try:
            with open(BL_DIR + "/brightness", "w", encoding="ascii") as f:
                f.write("%d\n" % value)
        except OSError as e:
            print("cannot write the brightness device: %s" % e, file=sys.stderr)
            return 1
        print("brightness set to %d of %d" % (value, vmax))
        try:
            running = json.loads(read_text(STATUS) or "{}").get("state") == "running"
        except ValueError:
            running = False
        if not running:
            print("note: the brightness service is not running; the panel follows as soon as it does")
        return 0
    cfg = Config()
    rm = Rm()
    try:
        rm.open()
        if not rm.read_byte(DPCD_BL_MODE) & LUMINANCE_MODE:
            raise RmError("the panel is not in luminance-control mode")
        want = to_mnits(pct, 100.0, cfg)
        rm.write_mnits(want)
        print("panel set to %.0f nits (no brightness device yet, written directly)" % (want / 1000.0))
        return 0
    except RmError as e:
        print("cannot set the brightness: %s" % e, file=sys.stderr)
        return 1
    finally:
        rm.close()


def cmd_status(as_json):
    raw = read_text(STATUS)
    try:
        st = json.loads(raw) if raw else {}
    except ValueError:
        st = {}
    if os.path.exists(DISABLED):
        st.setdefault("state", "off")
        st["disabled"] = read_text(DISABLED, "")
    st["device_now"] = os.path.isdir(BL_DIR)
    if as_json:
        print(json.dumps(st, sort_keys=True))
        return 0
    if not st.get("state"):
        print("brightness service: no status yet (not started)")
        return 1
    line = "brightness service: %s" % st["state"]
    if st.get("reason"):
        line += " - %s" % st["reason"]
    print(line)
    if st.get("state") == "running":
        vmax = bl_max() or 100
        pm = st.get("panel_mnits")
        print("  value %s of %s%s; written again after the panel lost it: %s times"
              % (st.get("target"), vmax, (", panel at %.0f nits" % (pm / 1000.0)) if isinstance(pm, int) else "",
                 st.get("reapplied", 0)))
    return 0


def main(argv):
    if len(argv) >= 2 and argv[1] == "--daemon":
        return Daemon().run()
    if len(argv) >= 2 and argv[1] == "--probe":
        return cmd_probe()
    if len(argv) >= 3 and argv[1] == "--set":
        return cmd_set(argv[2])
    if len(argv) >= 2 and argv[1] == "--status":
        return cmd_status("--json" in argv[2:])
    if len(argv) >= 2 and argv[1] == "--version":
        print("%s %s" % (PROG, VERSION))
        return 0
    print("usage: %s --daemon | --probe | --set PERCENT | --status [--json] | --version" % PROG, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
