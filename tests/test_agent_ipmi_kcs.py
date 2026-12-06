#!/usr/bin/env python3
"""Raw KCS (/dev/ipmi* ioctl) lane tests — a fake BMC behind mocked
ioctl/select syscalls.  Verifies request packing (ioctl numbers,
request struct fields, command byte layouts mirroring ipmitool) and
response handling (completion codes, netfn|1 pairing, recv filtering).

Run: python3 tests/test_agent_ipmi_kcs.py
"""

import ctypes
import os
import sys
import unittest
from unittest.mock import patch

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "agent"))

from cops_agent import ipmi_kcs  # noqa: E402


class FakeBmc(object):
    """In-memory BMC user table driven by the raw request stream."""

    def __init__(self):
        # slot -> {name, priv, ipmi, link, callin, enabled, password}
        self.users = {}
        self.requests = []  # (netfn, cmd, data bytes)

    def handle(self, netfn, cmd, data):
        self.requests.append((netfn, cmd, bytes(data)))
        if netfn != ipmi_kcs.NETFN_APP:
            return bytes([0xC1])  # unsupported
        if cmd == ipmi_kcs.CMD_GET_USER_NAME:
            u = self.users.get(data[0])
            if u is None:
                return bytes([0xCC])  # user id not present
            return bytes([0x00]) + u["name"].encode()[:16].ljust(
                16, b"\x00")
        if cmd == ipmi_kcs.CMD_SET_USER_NAME:
            self.users.setdefault(data[0], {"password": b""})
            self.users[data[0]].update(
                name=bytes(data[1:17]).split(b"\x00", 1)[0].decode(),
                priv=0x0F, ipmi=False, link=False, callin=False,
                enabled=False)
            return bytes([0x00])
        if cmd == ipmi_kcs.CMD_GET_USER_ACCESS:
            u = self.users.get(data[1])
            if u is None:
                return bytes([0xCC])
            access = (u.get("priv", 0x0F) & 0x0F)
            if u.get("ipmi"):
                access |= 0x10
            if u.get("link"):
                access |= 0x20
            if not u.get("callin"):
                access |= 0x40
            n_en = sum(1 for x in self.users.values()
                       if x.get("enabled"))
            # byte2: [7:6] requested-user enabled state (01b/10b),
            # [5:0] count of enabled user IDs.
            status = 0x40 if u.get("enabled") else 0x80
            return bytes([0x00, 16, status | (n_en & 0x3F), 1, access])
        if cmd == ipmi_kcs.CMD_SET_USER_PASSWORD:
            # Spec Table 22-35: byte1 = uid | (0x80 = 20-byte field);
            # byte2[1:0] = op (00 disable, 01 enable, 10 set, 11 test).
            uid = data[0] & 0x3F
            u = self.users.get(uid)
            if u is None or len(data) < 2:
                return bytes([0xCC])
            size = 20 if (data[0] & 0x80) else 16
            op = data[1] & 0x03
            if op == ipmi_kcs.PWD_OP_SET:
                if len(data) != size + 2:
                    return bytes([0xCC])
                u["password"] = bytes(data[2:]).rstrip(b"\x00")
                return bytes([0x00])
            if op == ipmi_kcs.PWD_OP_ENABLE:
                u["enabled"] = True
                return bytes([0x00])
            if op == ipmi_kcs.PWD_OP_DISABLE:
                u["enabled"] = False
                return bytes([0x00])
            return bytes([0xCC])  # test op: unimplemented fleet-wide
        if cmd == ipmi_kcs.CMD_SET_USER_ACCESS:
            # _ipmi_set_user_access layout: [0x80|flags|ch, uid, priv,
            # session].  Missing the apply-all bit or wrong length is
            # an invalid data field.
            if len(data) != 4 or not (data[0] & 0x80):
                return bytes([0xCC])
            u = self.users.get(data[1] & 0x3F)
            if u is None:
                return bytes([0xCC])
            u["priv"] = data[2] & 0x0F
            u["ipmi"] = bool(data[0] & 0x10)
            u["link"] = bool(data[0] & 0x20)
            u["callin"] = not bool(data[0] & 0x40)
            return bytes([0x00])
        if cmd == ipmi_kcs.CMD_SET_USER_PAYLOAD_ACCESS:
            return bytes([0x00])
        return bytes([0xC1])


class _KcsFixture(object):
    """Patches os.open/fcntl.ioctl/select so ipmi_kcs.Kcs talks to a
    FakeBmc.  Captures every SEND request struct for assertions."""

    def __init__(self, bmc):
        self.bmc = bmc
        self.sent = []

    def __enter__(self):
        self._open = patch.object(
            ipmi_kcs.os, "open", return_value=7).start()
        self._close = patch.object(ipmi_kcs.os, "close").start()
        self._sel = patch.object(
            ipmi_kcs.select, "select",
            side_effect=lambda r, w, x, t: (r, w, x)).start()
        self._ioctl = patch.object(
            ipmi_kcs.fcntl, "ioctl", side_effect=self._ioctl).start()
        self.addCleanup = patch.stopall
        return self

    def __exit__(self, *e):
        patch.stopall()

    def _ioctl(self, fd, magic, arg):
        if magic == ipmi_kcs.IPMICTL_SEND_COMMAND:
            req = arg
            n = req.msg.data_len
            data = ctypes.string_at(req.msg.data, n) if n else b""
            self.sent.append((req.msg.netfn, req.msg.cmd, data))
            rsp = self.bmc.handle(req.msg.netfn, req.msg.cmd, data)
            self._pending = (req.msg.netfn | 1, req.msg.cmd, rsp)
            return 0
        if magic == ipmi_kcs.IPMICTL_RECEIVE_MSG_TRUNC:
            netfn, cmd, rsp = self._pending
            arg.recv_type = ipmi_kcs.IPMI_RESPONSE_RECV_TYPE
            arg.msg.netfn = netfn
            arg.msg.cmd = cmd
            arg.msg.data_len = len(rsp)
            ctypes.memmove(arg.msg.data, rsp, len(rsp))
            return 0
        raise OSError("unexpected ioctl 0x%x" % magic)


class KcsTransportTest(unittest.TestCase):
    def test_send_packs_request_fields(self):
        bmc = FakeBmc()
        bmc.users[2] = {"name": "", "priv": 0x0F, "ipmi": False,
                        "link": False, "callin": False, "enabled": False,
                        "password": b""}
        with _KcsFixture(bmc) as fx:
            with ipmi_kcs.Kcs("/dev/ipmi0") as k:
                ipmi_kcs.get_user_name(k, 2)
        netfn, cmd, data = fx.sent[0]
        self.assertEqual(netfn, ipmi_kcs.NETFN_APP)
        self.assertEqual(cmd, ipmi_kcs.CMD_GET_USER_NAME)
        self.assertEqual(data, bytes([2]))

    def test_recv_filters_wrong_netfn_cmd(self):
        bmc = FakeBmc()
        with _KcsFixture(bmc):
            k = ipmi_kcs.Kcs()
            # Feed an unrelated response then a matching one via a
            # custom recv handler.
            calls = {"n": 0}
            def ioctl(fd, magic, arg):
                if magic == ipmi_kcs.IPMICTL_SEND_COMMAND:
                    return 0
                calls["n"] += 1
                arg.recv_type = ipmi_kcs.IPMI_RESPONSE_RECV_TYPE
                if calls["n"] == 1:
                    arg.msg.netfn = 0x07  # wrong netfn for our req
                    arg.msg.cmd = 0x99
                    arg.msg.data_len = 1
                    ctypes.memmove(arg.msg.data, b"\x00", 1)
                else:
                    arg.msg.netfn = ipmi_kcs.NETFN_APP | 1
                    arg.msg.cmd = ipmi_kcs.CMD_GET_USER_NAME
                    body = bytes([0x00]) + b"root".ljust(16, b"\x00")
                    arg.msg.data_len = len(body)
                    ctypes.memmove(arg.msg.data, body, len(body))
                return 0
            with patch.object(ipmi_kcs.fcntl, "ioctl",
                              side_effect=ioctl):
                rsp = k.command(ipmi_kcs.NETFN_APP,
                                ipmi_kcs.CMD_GET_USER_NAME,
                                bytes([1]))
            self.assertEqual(rsp[0], 0x00)
            self.assertGreaterEqual(calls["n"], 2)
            k.close()

    def test_recv_timeout_raises(self):
        bmc = FakeBmc()
        with _KcsFixture(bmc):
            k = ipmi_kcs.Kcs(timeout=0.05)
            with patch.object(ipmi_kcs.select, "select",
                              return_value=([], [], [])):
                with self.assertRaises(ipmi_kcs.KcsError):
                    k.command(0x06, 0x01)
            k.close()

    def test_get_user_name_decodes_and_handles_absent(self):
        bmc = FakeBmc()
        bmc.users[3] = {"name": "cops", "priv": 0x04, "ipmi": True,
                        "link": True, "callin": True, "enabled": True,
                        "password": b"x"}
        with _KcsFixture(bmc):
            with ipmi_kcs.Kcs() as k:
                self.assertEqual(ipmi_kcs.get_user_name(k, 3), "cops")
                self.assertIsNone(ipmi_kcs.get_user_name(k, 9))

    def test_get_user_access_flags(self):
        bmc = FakeBmc()
        bmc.users[4] = {"name": "ops", "priv": 0x04, "ipmi": True,
                        "link": True, "callin": True, "enabled": True,
                        "password": b"x"}
        with _KcsFixture(bmc):
            with ipmi_kcs.Kcs() as k:
                a = ipmi_kcs.get_user_access(k, 1, 4)
        self.assertEqual(a["priv"], 0x04)
        self.assertTrue(a["ipmi"])
        self.assertTrue(a["link"])
        self.assertTrue(a["callin"])

    def test_set_password_emits_16byte_set_op(self):
        bmc = FakeBmc()
        bmc.users[2] = {"name": "", "priv": 0x0F, "ipmi": False,
                        "link": False, "callin": False, "enabled": False,
                        "password": b""}
        with _KcsFixture(bmc) as fx:
            with ipmi_kcs.Kcs() as k:
                ipmi_kcs.set_user_password(k, 2, "0123456789abcdef")
        _nf, cmd, data = fx.sent[-1]
        self.assertEqual(cmd, ipmi_kcs.CMD_SET_USER_PASSWORD)
        # spec Table 22-35: [uid | size<<7, op, pw...]
        self.assertEqual(data[0], 2)       # uid, 16-byte flag clear
        self.assertEqual(data[1], ipmi_kcs.PWD_OP_SET)  # op in byte 2
        self.assertEqual(len(data), 18)
        self.assertEqual(data[2:], b"0123456789abcdef")

    def test_set_password_falls_back_to_20byte_on_cc_cc(self):
        """cradle* AMI BMCs reject the 16-byte field as invalid — the
        second form must be the 20-byte field (fleet-verified)."""
        class F16Bmc(FakeBmc):
            def handle(self, netfn, cmd, data):
                if cmd == ipmi_kcs.CMD_SET_USER_PASSWORD and \
                        (data[1] & 0x03) == ipmi_kcs.PWD_OP_SET and \
                        len(data) == 18:
                    return bytes([0xCC])
                return super(F16Bmc, self).handle(netfn, cmd, data)
        bmc = F16Bmc()
        bmc.users[2] = {"name": "", "priv": 0x0F, "ipmi": False,
                        "link": False, "callin": False, "enabled": False,
                        "password": b""}
        with _KcsFixture(bmc) as fx:
            with ipmi_kcs.Kcs() as k:
                size = ipmi_kcs.set_user_password(k, 2, "0123456789abcdef")
        self.assertEqual(size, 20)
        reqs = [s for s in fx.sent if s[1] ==
                ipmi_kcs.CMD_SET_USER_PASSWORD]
        self.assertEqual([len(r[2]) for r in reqs], [18, 22])
        self.assertEqual(reqs[1][2][0], 0x82)  # byte1 bit7 = 20B field
        self.assertEqual(reqs[1][2][1], ipmi_kcs.PWD_OP_SET)
        self.assertEqual(bmc.users[2]["password"], b"0123456789abcdef")

    def test_set_password_non_cc_failure_surfaces(self):
        class RejBmc(FakeBmc):
            def handle(self, netfn, cmd, data):
                if cmd == ipmi_kcs.CMD_SET_USER_PASSWORD:
                    return bytes([0xC3])  # destination unavailable
                return super(RejBmc, self).handle(netfn, cmd, data)
        bmc = RejBmc()
        bmc.users[2] = {"name": "", "priv": 0x0F, "ipmi": False,
                        "link": False, "callin": False, "enabled": False,
                        "password": b""}
        with _KcsFixture(bmc):
            with ipmi_kcs.Kcs() as k:
                with self.assertRaises(ipmi_kcs.KcsError) as ctx:
                    ipmi_kcs.set_user_password(k, 2, "pw")
        self.assertIn("cc=0xc3", str(ctx.exception))

    def test_setaccess_and_enable_byte_layouts(self):
        bmc = FakeBmc()
        bmc.users[3] = {"name": "", "priv": 0x0F, "ipmi": False,
                        "link": False, "callin": False, "enabled": False,
                        "password": b""}
        with _KcsFixture(bmc) as fx:
            with ipmi_kcs.Kcs() as k:
                ipmi_kcs.set_user_access(k, 1, 3)
                ipmi_kcs.user_enable(k, 3)
        sa, ue = fx.sent[-2], fx.sent[-1]
        self.assertEqual(sa[1], ipmi_kcs.CMD_SET_USER_ACCESS)
        # _ipmi_set_user_access: [0x80|ipmi0x10|link0x20|ch1, uid,
        # priv, session=0] — callin bit (0x40) clear = callin allowed
        self.assertEqual(list(sa[2]), [0xB1, 0x03, 0x04, 0x00])
        self.assertEqual(ue[1], ipmi_kcs.CMD_SET_USER_PASSWORD)
        self.assertEqual(list(ue[2][:2]), [0x03, ipmi_kcs.PWD_OP_ENABLE])
        self.assertTrue(bmc.users[3]["enabled"])
        self.assertEqual(bmc.users[3]["priv"], 0x04)
        self.assertTrue(bmc.users[3]["ipmi"])

    def test_nonzero_cc_raises_kcs_error(self):
        bmc = FakeBmc()
        with _KcsFixture(bmc):
            with ipmi_kcs.Kcs() as k:
                # password-set on a slot with no user -> cc 0xcc
                with self.assertRaises(ipmi_kcs.KcsError) as ctx:
                    ipmi_kcs.set_user_password(k, 9, "x")
        self.assertIn("cc=0xcc", str(ctx.exception))


class KcsLaneFlowTest(unittest.TestCase):
    """_kcs_users/_commit_kcs end-to-end against the fake BMC."""

    def _world(self, users):
        bmc = FakeBmc()
        bmc.users.update(users)
        return _KcsFixture(bmc), bmc

    def test_kcs_users_shape_and_absent_slots(self):
        fx, _bmc = self._world({
            3: {"name": "root", "priv": 0x04, "ipmi": True,
                "link": True, "callin": True, "enabled": True,
                "password": b"x"},
            5: {"name": "", "priv": 0x0F, "ipmi": False,
                "link": False, "callin": False, "enabled": False,
                "password": b""}})
        from cops_agent import bmc_provision
        with fx:
            users, err = bmc_provision._kcs_users()
        self.assertIsNotNone(users, err)
        self.assertEqual(users[3]["name"], "root")
        self.assertEqual(users[3]["priv"], "ADMINISTRATOR")
        self.assertEqual(users[5]["name"], "")
        # slots that answered "no user" are absent → reusable
        self.assertNotIn(2, users)

    def test_kcs_users_none_on_dead_transport(self):
        bmc = FakeBmc()
        with patch.object(ipmi_kcs.fcntl, "ioctl",
                          side_effect=OSError("EIO")), \
             patch.object(ipmi_kcs.os, "open", return_value=7), \
             patch.object(ipmi_kcs.os, "close"), \
             patch.object(ipmi_kcs.select, "select",
                          return_value=([7], [], [])):
            from cops_agent import bmc_provision
            users, err = bmc_provision._kcs_users()
        self.assertIsNone(users)
        self.assertIn("kcs", err)

    def test_commit_kcs_full_sequence(self):
        fx, bmc = self._world({
            2: {"name": "", "priv": 0x0F, "ipmi": False,
                "link": False, "callin": False, "enabled": False,
                "password": b""}})
        from cops_agent import bmc_provision
        with fx:
            ok, detail = bmc_provision._commit_kcs(2, "0123456789abcdef")
        self.assertTrue(ok, detail)
        u = bmc.users[2]
        self.assertEqual(u["name"], "cops")
        self.assertEqual(u["priv"], 0x04)
        self.assertTrue(u["enabled"])
        self.assertTrue(u["ipmi"])
        self.assertEqual(u["password"], b"0123456789abcdef")

    def test_commit_kcs_write_rejection_is_honest(self):
        class RejectBmc(FakeBmc):
            def handle(self, netfn, cmd, data):
                if cmd == ipmi_kcs.CMD_SET_USER_PASSWORD:
                    return bytes([0xCC])  # like the rds wall
                return super(RejectBmc, self).handle(netfn, cmd, data)
        bmc = RejectBmc()
        bmc.users[2] = {"name": "", "priv": 0x0F, "ipmi": False,
                        "link": False, "callin": False, "enabled": False,
                        "password": b""}
        from cops_agent import bmc_provision
        with _KcsFixture(bmc):
            ok, detail = bmc_provision._commit_kcs(2, "pw0123456789abcd")
        self.assertFalse(ok)
        self.assertIn("kcs", detail)
        self.assertIn("cc=0xcc", detail)


if __name__ == "__main__":
    unittest.main()
