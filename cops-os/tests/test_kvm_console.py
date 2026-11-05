import hashlib
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch

SPEC = importlib.util.spec_from_file_location("kvm_console", Path(__file__).resolve().parents[1] / "scripts/kvm_console.py")
console = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(console)


class ConsoleTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.iso = self.root / "upstream.iso"
        self.iso.write_bytes(b"synthetic ISO input, not a real boot image")
        self.sha = hashlib.sha256(self.iso.read_bytes()).hexdigest()
        self.work = self.root / "vm"
        self.work.mkdir(mode=0o700)
        self.qemu = self.root / "qemu"
        self.qemu.write_text("fixture only")
        self.qemu.chmod(0o700)
        self.usage = patch.object(console.shutil, "disk_usage", return_value=type("Usage", (), {"total": 1024 ** 4, "free": 900 * 1024 ** 3})())
        self.usage.start()
        self.addCleanup(self.usage.stop)
        self.access = patch.object(console.os, "access", return_value=True)
        self.access.start()
        self.addCleanup(self.access.stop)
        self.socket = patch.object(console.socket, "socket")
        self.mock_socket = self.socket.start()
        self.addCleanup(self.socket.stop)

    def plan(self, **kwargs):
        values = dict(iso=self.iso, sha256=self.sha, workspace=self.work, vnc_port=5919, qemu=self.qemu)
        values.update(kwargs)
        return console.prepare(**values)

    def test_plan_isolated_resources_and_no_launch(self):
        with patch.object(console.subprocess, "Popen") as launch:
            result = self.plan()
            launch.assert_not_called()
        argv = result["argv"]
        self.assertIn("127.0.0.1:19,password=on", argv)
        self.assertIn("user,id=isolated,restrict=on", argv)
        self.assertIn("-no-reboot", argv)
        self.assertIn("-no-shutdown", argv)
        self.assertIn("-S", argv)
        self.assertEqual(argv[argv.index("-m") + 1], "4096")
        self.assertEqual(argv[argv.index("-smp") + 1], "4")
        self.assertEqual(argv[argv.index("-machine") + 1], "q35")
        self.assertEqual(list(self.work.iterdir()), [])

    def test_firmware_pair_required_and_paths_validated(self):
        code = self.root / "OVMF_CODE.fd"
        code.write_bytes(b"synthetic immutable firmware code")
        with self.assertRaisesRegex(ValueError, "together"):
            self.plan(firmware_code=code)
        with self.assertRaisesRegex(ValueError, "together"):
            self.plan(firmware_vars_template=code)
        alias = self.root / "vars-alias.fd"
        alias.symlink_to(code)
        with self.assertRaisesRegex(ValueError, "symlink"):
            self.plan(firmware_code=code, firmware_vars_template=alias)
        invalid = self.root / "vars,injection.fd"
        invalid.write_bytes(b"variables")
        with self.assertRaisesRegex(ValueError, "option characters"):
            self.plan(firmware_code=code, firmware_vars_template=invalid)
        with self.assertRaisesRegex(ValueError, "regular file"):
            self.plan(firmware_code=code, firmware_vars_template=self.root)
        self.assertEqual(list(self.work.iterdir()), [])

    def test_uefi_uses_private_variable_clone_and_readonly_code(self):
        code = self.root / "OVMF_CODE.fd"
        template = self.root / "OVMF_VARS.fd"
        code.write_bytes(b"synthetic code")
        template.write_bytes(b"synthetic initial variables")
        code.chmod(0o400)
        template.chmod(0o400)
        originals = (code.read_bytes(), template.read_bytes())
        plan = self.plan(firmware_code=code, firmware_vars_template=template)
        self.assertEqual(list(self.work.iterdir()), [])
        process = MagicMock(pid=123)
        process.poll.return_value = None
        with patch.object(console.subprocess, "Popen", return_value=process) as launch:
            with patch.object(console, "QMP"):
                result = console.start(plan)
        private_vars = self.work / "firmware-vars.fd"
        self.assertEqual(private_vars.read_bytes(), originals[1])
        self.assertEqual(private_vars.stat().st_mode & 0o777, 0o600)
        argv = launch.call_args.args[0]
        self.assertIn(f"if=pflash,format=raw,unit=0,readonly=on,file={code}", argv)
        self.assertIn(f"if=pflash,format=raw,unit=1,file={private_vars}", argv)
        self.assertFalse(any(str(template) in value for value in argv))
        self.assertEqual((code.read_bytes(), template.read_bytes()), originals)
        metadata = json.loads((self.work / "metadata.json").read_text())
        self.assertEqual(metadata["firmware"]["vars_template"]["sha256"], hashlib.sha256(originals[1]).hexdigest())
        self.assertEqual(metadata["firmware"], result["firmware"])

    def test_changed_firmware_refuses_launch(self):
        code = self.root / "code.fd"
        template = self.root / "vars.fd"
        code.write_bytes(b"code")
        template.write_bytes(b"variables")
        plan = self.plan(firmware_code=code, firmware_vars_template=template)
        template.write_bytes(b"changed after validation")
        with patch.object(console.subprocess, "Popen") as launch:
            with self.assertRaisesRegex(ValueError, "changed since preflight"):
                console.start(plan)
            launch.assert_not_called()
        self.assertEqual(list(self.work.iterdir()), [])

    def test_bad_hash_never_launches_or_writes(self):
        with patch.object(console.subprocess, "Popen") as launch:
            with self.assertRaisesRegex(ValueError, "checksum"):
                self.plan(sha256="0" * 64)
            launch.assert_not_called()
        self.assertEqual(list(self.work.iterdir()), [])

    def test_symlink_occupied_and_unsafe_workspaces_rejected(self):
        link = self.root / "alias.iso"
        link.symlink_to(self.iso)
        with self.assertRaisesRegex(ValueError, "symlink"):
            self.plan(iso=link)
        (self.work / "existing").write_text("do not touch")
        with self.assertRaisesRegex(ValueError, "empty"):
            self.plan()
        with self.assertRaisesRegex(ValueError, "beneath"):
            self.plan(workspace="/var/lib")

    def test_projected_capacity_blocks_before_launch(self):
        with patch.object(console.shutil, "disk_usage", return_value=type("Usage", (), {"total": 100 * 1024 ** 3, "free": 90 * 1024 ** 3})()):
            with patch.object(console.subprocess, "Popen") as launch:
                with self.assertRaisesRegex(ValueError, "60% quota"):
                    self.plan()
                launch.assert_not_called()
        self.assertEqual(list(self.work.iterdir()), [])

    def test_missing_kvm_and_occupied_port_rejected(self):
        with patch.object(console.os, "access", return_value=False):
            with self.assertRaisesRegex(ValueError, "/dev/kvm"):
                self.plan()
        self.mock_socket.return_value.__enter__.return_value.bind.side_effect = OSError("occupied")
        with self.assertRaisesRegex(OSError, "occupied"):
            self.plan()

    def test_answer_image_attached_readonly_usb_and_validated(self):
        answer = self.root / "answer.img"
        answer.write_bytes(b"synthetic proxmox-ais volume")
        plan = self.plan(answer_image=answer)
        argv = plan["argv"]
        self.assertIn("qemu-xhci,id=xhci", argv)
        self.assertIn(f"if=none,id=answer0,format=raw,readonly=on,file={answer}", argv)
        self.assertIn("usb-storage,bus=xhci.0,drive=answer0", argv)
        self.assertEqual(plan["answer_image"], str(answer))
        self.assertEqual(list(self.work.iterdir()), [])
        with self.assertRaisesRegex(ValueError, "regular file"):
            self.plan(answer_image=self.root / "missing.img")
        alias = self.root / "answer-alias.img"
        alias.symlink_to(answer)
        with self.assertRaisesRegex(ValueError, "symlink"):
            self.plan(answer_image=alias)

    def test_launch_argv_password_not_exposed_and_qmp_before_cont(self):
        plan = self.plan()
        process = MagicMock(pid=123)
        process.poll.return_value = None
        with patch.object(console.subprocess, "Popen", return_value=process) as launch:
            with patch.object(console, "QMP") as qmp:
                result = console.start(plan)
        launch.assert_called_once()
        self.assertEqual(launch.call_args.args[0], plan["argv"])
        self.assertNotIn("shell", launch.call_args.kwargs)
        secret = (self.work / "vnc-password").read_text().strip()
        self.assertNotIn(secret, json.dumps(result))
        self.assertNotIn(secret, (self.work / "metadata.json").read_text())
        self.assertEqual((self.work / "disk.raw").stat().st_size, console.DISK_BYTES)
        for name in ("vnc-password", "metadata.json"):
            self.assertEqual((self.work / name).stat().st_mode & 0o777, 0o600)
        commands = qmp.return_value.command.call_args_list
        self.assertEqual(commands[0].args[0], "set_password")
        self.assertEqual(commands[1].args[0], "cont")
        qmp.return_value.close.assert_called_once()
        self.assertTrue(result["console_ready"])

    def test_inspect_queries_only_no_vm_lifecycle(self):
        record = {"schema": 1, "workspace": str(self.work)}
        console.private_file(self.work / "metadata.json", json.dumps(record))
        with patch.object(console, "QMP") as qmp:
            qmp.return_value.command.return_value = {"fixture": True}
            with patch.object(console.subprocess, "Popen") as launch:
                result = console.inspect(self.work)
                launch.assert_not_called()
        self.assertEqual(set(result), {"status", "kvm", "vnc"})
        self.assertEqual([call.args[0] for call in qmp.return_value.command.call_args_list],
                         ["query-status", "query-kvm", "query-vnc"])

    def test_qmp_handshake_event_filter_and_error_redaction(self):
        class Stream:
            def __init__(self):
                self.messages = [b'{"QMP": {"version": {}}}\n']
                self.writes = []
                self.closed = False

            def write(self, raw):
                value = json.loads(raw)
                self.writes.append(value)
                self.messages.append(b'{"event": "RESUME"}\n')
                response = {"id": value["id"], "return": {}}
                if value["execute"] == "set_password":
                    response = {"id": value["id"], "error": {"desc": "secret-value"}}
                self.messages.append(json.dumps(response).encode() + b"\n")

            def readline(self, size):
                return self.messages.pop(0)

            def flush(self):
                pass

            def close(self):
                self.closed = True

        stream = Stream()
        self.mock_socket.return_value.makefile.return_value = stream
        qmp = console.QMP(self.work / "qmp.sock")
        self.assertEqual(stream.writes[0]["execute"], "qmp_capabilities")
        self.assertEqual(qmp.command("query-status"), {})
        with self.assertRaisesRegex(ValueError, "QMP operation failed: set_password") as error:
            qmp.command("set_password", {"password": "secret-value"})
        self.assertNotIn("secret-value", str(error.exception))
        qmp.close()
        self.assertTrue(stream.closed)


if __name__ == "__main__":
    unittest.main()
