"""Minimal in-band IPMI client over the kernel ``/dev/ipmi*`` device.

Last-resort provisioning lane for nodes whose BMC driver is loaded
(``/dev/ipmi0`` present, ``ipmi_devintf``/``ipmi_si`` modules bound) but
no userspace tool exists — the ``ipmi_config_missing`` class.  Speaks
the documented uapi ioctl contract (``linux/ipmi.h`` —
``IPMICTL_SEND_COMMAND`` / ``IPMICTL_RECEIVE_MSG_TRUNC``) that
``ipmitool -I open`` uses; command payloads mirror ipmitool's own byte
layouts for the user-management verbs provisioning needs.

Scope is deliberately narrow: READ (Get User Name / Get User Access) and
the four WRITES the ipmitool lane emits (Set User Password 16-byte form,
Set User Name, Set User Access, User Enable, plus a best-effort SOL
payload-enable).  No network, no channel probing — channel 1 only, same
as the tool lanes.
"""

import ctypes
import fcntl
import os
import select
import time


# uapi ioctl numbers (x86_64): _IOC(dir, type='i', nr, size).
# SEND is _IOR (dir=2); RECEIVE_MSG_TRUNC is _IOWR (dir=3).
# struct ipmi_req = 40 bytes, struct ipmi_recv = 48 bytes.
IPMICTL_SEND_COMMAND = (2 << 30) | (ord("i") << 8) | 13 | (40 << 16)
IPMICTL_RECEIVE_MSG_TRUNC = (3 << 30) | (ord("i") << 8) | 11 | (48 << 16)

IPMI_RESPONSE_RECV_TYPE = 1

NETFN_APP = 0x06
NETFN_TRANSPORT = 0x0C

CMD_SET_USER_ACCESS = 0x43
CMD_GET_USER_ACCESS = 0x44
CMD_SET_USER_NAME = 0x45
CMD_GET_USER_NAME = 0x46
CMD_SET_USER_PASSWORD = 0x47
CMD_SET_USER_PAYLOAD_ACCESS = 0x4C

# Set User Password rqData2[1:0] operations (spec Table 22-35).
PWD_OP_DISABLE = 0x00
PWD_OP_ENABLE = 0x01
PWD_OP_SET = 0x02
PWD_OP_TEST = 0x03  # unimplemented fleet-wide — never emitted

PRIV_ADMIN = 0x04
PRIV_NO_ACCESS = 0x0F


class KcsError(Exception):
    """Transport or BMC-side failure — carries the completion code
    when the BMC answered (``cc=0xNN``) so failure detail stays
    actionable."""


class _IpmiMsg(ctypes.Structure):
    _fields_ = [("netfn", ctypes.c_ubyte),
                ("cmd", ctypes.c_ubyte),
                ("data_len", ctypes.c_ushort),
                ("_pad", ctypes.c_uint),
                ("data", ctypes.c_void_p)]


class _IpmiReq(ctypes.Structure):
    _fields_ = [("addr", ctypes.c_void_p),
                ("addr_len", ctypes.c_uint),
                ("_pad", ctypes.c_uint),
                ("msgid", ctypes.c_long),
                ("msg", _IpmiMsg)]


class _IpmiRecv(ctypes.Structure):
    _fields_ = [("recv_type", ctypes.c_int),
                ("_p0", ctypes.c_uint),
                ("addr", ctypes.c_void_p),
                ("addr_len", ctypes.c_uint),
                ("_p1", ctypes.c_uint),
                ("msgid", ctypes.c_long),
                ("msg", _IpmiMsg)]


class _SysIntfAddr(ctypes.Structure):
    """uapi ``struct ipmi_system_interface_addr`` — the delivery
    address for a LOCAL send.  addr_type 0x0c =
    IPMI_SYSTEM_INTERFACE_ADDR_TYPE; channel must be IPMI_BMC_CHANNEL
    (0x0f — the BMC's own channel, fleet-verified: channel 0 is EINVAL).
    The driver rejects addr=NULL with EINVAL — this struct is
    mandatory, matching ipmitool's own sends."""
    _fields_ = [("addr_type", ctypes.c_int),
                ("channel", ctypes.c_short),
                ("lun", ctypes.c_ubyte),
                ("_pad", ctypes.c_ubyte)]


class Kcs(object):
    """One ``/dev/ipmi*`` handle — request/response pairs only.

    ``command(netfn, cmd, data)`` returns the raw response data bytes
    INCLUDING the completion code at offset 0; callers decide what a
    nonzero cc means (Test User Password legitimately answers 0x80).
    """

    def __init__(self, dev="/dev/ipmi0", timeout=5.0):
        self.dev = dev
        self.timeout = timeout
        self.fd = os.open(dev, os.O_RDWR)

    def close(self):
        try:
            os.close(self.fd)
        except OSError:
            pass

    def __enter__(self):
        return self

    def __exit__(self, *_exc):
        self.close()

    def command(self, netfn, cmd, data=b""):
        data = bytes(data)
        wbuf = ctypes.create_string_buffer(data, max(len(data), 1))
        addr = _SysIntfAddr(0x0C, 0x0F, 0, 0)  # IPMI_BMC_CHANNEL
        req = _IpmiReq()
        req.addr = ctypes.cast(ctypes.byref(addr),
                               ctypes.c_void_p).value
        req.addr_len = ctypes.sizeof(addr)
        self._msgid = getattr(self, "_msgid", 0) + 1
        req.msgid = self._msgid
        req.msg.netfn = netfn
        req.msg.cmd = cmd
        req.msg.data_len = len(data)
        req.msg.data = ctypes.cast(wbuf, ctypes.c_void_p).value or 0
        try:
            fcntl.ioctl(self.fd, IPMICTL_SEND_COMMAND, req)
        except OSError as e:
            raise KcsError("kcs send nf=0x%02x cmd=0x%02x: %s"
                           % (netfn, cmd, e))
        abuf = ctypes.create_string_buffer(32)
        rbuf = ctypes.create_string_buffer(1024)
        recv = _IpmiRecv()
        recv.addr = ctypes.cast(abuf, ctypes.c_void_p).value
        recv.addr_len = 32
        recv.msg.data = ctypes.cast(rbuf, ctypes.c_void_p).value
        recv.msg.data_len = 1024
        deadline = time.monotonic() + self.timeout
        while True:
            wait = deadline - time.monotonic()
            if wait <= 0:
                raise KcsError("kcs recv nf=0x%02x cmd=0x%02x: timeout"
                               % (netfn, cmd))
            try:
                r, _w, _x = select.select([self.fd], [], [], wait)
            except OSError as e:
                raise KcsError("kcs poll: %s" % e)
            if not r:
                continue
            try:
                fcntl.ioctl(self.fd, IPMICTL_RECEIVE_MSG_TRUNC, recv)
            except OSError as e:
                raise KcsError("kcs recv nf=0x%02x cmd=0x%02x: %s"
                               % (netfn, cmd, e))
            if recv.recv_type != IPMI_RESPONSE_RECV_TYPE:
                continue  # async event / other traffic — keep waiting
            if recv.msg.netfn != (netfn | 1) or recv.msg.cmd != cmd:
                continue  # not our response
            n = min(recv.msg.data_len, 1024)
            return rbuf.raw[:n]


def _want_cc(k, netfn, cmd, data, what):
    rsp = k.command(netfn, cmd, data)
    if not rsp:
        raise KcsError("%s: empty response" % what)
    if rsp[0] != 0x00:
        raise KcsError("%s: cc=0x%02x" % (what, rsp[0]))
    return rsp


# -- user-table primitives ---------------------------------------------------


def get_user_name(k, uid):
    """None when the slot reports no user (cc 0xcc), else the decoded
    name (may be empty)."""
    rsp = k.command(NETFN_APP, CMD_GET_USER_NAME, bytes([uid]))
    if not rsp:
        raise KcsError("get user name: empty response")
    if rsp[0] != 0x00:
        return None
    return bytes(rsp[1:17]).split(b"\x00", 1)[0].decode(
        "ascii", errors="replace")


def get_user_access(k, channel, uid):
    """{enabled, priv, ipmi, link, callin} — rsp byte3[7:6] carries the
    requested user's enabled state (01b=enabled, 10b=disabled); byte5
    carries callin(0x40-set=callback)/link(0x20)/ipmi(0x10)/priv.
    None on a nonzero completion code."""
    rsp = k.command(NETFN_APP, CMD_GET_USER_ACCESS,
                    bytes([channel, uid]))
    if not rsp or rsp[0] != 0x00 or len(rsp) < 5:
        return None
    access = rsp[4]
    return {
        "enabled": (rsp[2] & 0xC0) == 0x40,
        "priv": access & 0x0F,
        "ipmi": bool(access & 0x10),
        "link": bool(access & 0x20),
        "callin": not bool(access & 0x40),
    }


def set_user_name(k, uid, name):
    nb = name.encode("ascii", errors="replace")[:16]
    _want_cc(k, NETFN_APP, CMD_SET_USER_NAME,
             bytes([uid]) + nb.ljust(16, b"\x00"), "set user name")


def set_user_password(k, uid, password):
    """Commit the password; returns the field size that landed (16 or
    20).  Wire form per spec Table 22-35 / ipmitool
    _ipmi_set_user_password: byte1 = uid | (0x80 when 20-byte field),
    byte2 = op in low bits, bytes 3:18/22 = password.  16B first —
    the only form some firmwares accept; 20B retried on cc=0xcc."""
    for size in (16, 20):
        pb = password.encode("ascii")[:size]
        rsp = k.command(NETFN_APP, CMD_SET_USER_PASSWORD,
                        bytes([uid | (0x80 if size == 20 else 0x00),
                               PWD_OP_SET])
                        + pb.ljust(size, b"\x00"))
        if rsp and rsp[0] == 0x00:
            return size
        if not rsp or rsp[0] != 0xCC:
            # A failure other than "invalid data field" is not a
            # field-size problem — report it directly.
            cc = rsp[0] if rsp else 0xFF
            raise KcsError("set user password: cc=0x%02x" % cc)
    raise KcsError("set user password: cc=0xcc (16B and 20B forms "
                   "rejected)")


def set_user_access(k, channel, uid, priv=PRIV_ADMIN,
                    callin=True, link=True, ipmi=True):
    """Mirror of `ipmitool channel setaccess <ch> <uid> callin=on ipmi=on
    link=on privilege=<n>` — the all-apply 4-byte request per
    _ipmi_set_user_access: byte1 = 0x80 (apply all) | callin_callback
    (0x40 — CLEAR for callin=on: the bit means callback REQUIRED) |
    link (0x20) | ipmi-msg (0x10) | channel; byte2 = uid; byte3 =
    privilege limit; byte4 = session limit (0 = channel default)."""
    flags = (0x00 if callin else 0x40) | (0x20 if link else 0) \
        | (0x10 if ipmi else 0)
    _want_cc(k, NETFN_APP, CMD_SET_USER_ACCESS,
             bytes([0x80 | flags | (channel & 0x0F), uid & 0x3F,
                    priv & 0x0F, 0x00]), "set user access")


def user_enable(k, uid):
    """Mirror of `ipmitool user enable <uid>` — Set User Password with
    the enable op (byte2 = 0x01); the password field is sent padded
    per ipmitool's 18-byte form (spec: present-but-ignored)."""
    _want_cc(k, NETFN_APP, CMD_SET_USER_PASSWORD,
             bytes([uid, PWD_OP_ENABLE]) + b"\x00" * 16,
             "user enable")


def sol_payload_enable(k, channel, uid):
    """Best-effort mirror of `ipmitool sol payload enable` — 6-byte
    Set User Payload Access: [ch, uid | op<<6 (0=enable, 1=disable),
    std-payload-1 (SOL) bit, std2, oem1, oem2].  Returns the
    completion code so callers can warn without failing the commit."""
    rsp = k.command(NETFN_APP, CMD_SET_USER_PAYLOAD_ACCESS,
                    bytes([channel & 0x0F, uid & 0x3F,
                           0x02, 0x00, 0x00, 0x00]))
    return rsp[0] if rsp else 0xFF
