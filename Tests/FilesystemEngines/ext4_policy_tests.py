"""Generated superblocks only. Run with python3 -B Tests/FilesystemEngines/ext4_policy_tests.py."""
import ctypes
import os
from pathlib import Path
from struct import pack_into
import subprocess
import tempfile
import unittest
from uuid import UUID

from ext4_lab import Result, SyntheticHandoff, simulate

INVALID, UNSUPPORTED, UNCLEAN, CHECKSUM_ERROR, CANDIDATE = range(5)
CAPACITY = 32768 * 4096


def crc_entry(n):
    for _ in range(8):
        n = (n >> 1) ^ (0x82F63B78 if n & 1 else 0)
    return n


TABLE = [crc_entry(i) for i in range(256)]


def header(*changes):
    data = bytearray(4096)
    s = memoryview(data)[1024:2048]
    s[104:120] = bytes(range(16))
    for offset, value in [(0, 8192), (4, 32768), (12, 1000), (16, 300),
                          (24, 2), (28, 2), (32, 32768), (36, 32768), (40, 8192),
                          (56, 0x0001EF53), (76, 1), (84, 11), (88, 256),
                          (92, 0x3C), (96, 0x2C2), (100, 0x46B), (224, 8),
                          (254, 64), (373, 1), *changes]:
        pack_into("<I", s, offset, value)
    crc = 0xFFFFFFFF
    for byte in s[:1020]:
        crc = TABLE[(byte ^ crc) & 255] ^ (crc >> 8)
    pack_into("<I", s, 1020, crc)
    return bytes(data)


class Screening(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        scratch = tempfile.TemporaryDirectory()
        cls.addClassCleanup(scratch.cleanup)
        lib = Path(scratch.name) / "screen.dylib"
        subprocess.run(["clang", "-Wall", "-Werror", "-dynamiclib", str(Path(__file__).with_name("ext4_probe.c")),
                        "-framework", "DiskArbitration", "-framework", "CoreFoundation", "-framework",
                        "SystemConfiguration", "-framework", "IOKit", "-o", str(lib)], check=True)
        imports = subprocess.check_output(["nm", "-u", str(lib)], text=True)
        for symbol in ("_fork", "_execve", "_mkdir", "_mkdirat", "_posix_spawn", "_system", "_mount",
                       "_unmount", "_ioctl", "_pread", "_DADiskCopyIOMedia", "_SCDynamicStoreCopyConsoleUser"):
            if symbol in imports.split():
                raise AssertionError("Unexpected system call: " + symbol)
        cls.lib = ctypes.CDLL(str(lib))
        cls.lib.inspect_fixture.argtypes = [ctypes.c_char_p, ctypes.c_size_t, ctypes.c_uint64, ctypes.c_int]
        cls.lib.identify_fixture.argtypes = []
        cls.lib.production_worker.argtypes = [ctypes.c_int]
        writer = Path(scratch.name) / "preference.dylib"
        subprocess.run(["clang", "-Wall", "-Werror", "-dynamiclib", str(Path(__file__).with_name("ext4_control_probe.c")),
                        "-o", str(writer)], check=True)
        cls.writer = ctypes.CDLL(str(writer))
        cls.writer.preference.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int, ctypes.c_int]
        cls.lib.arrival.argtypes = [ctypes.c_char_p] * 5 + [ctypes.c_uint64, ctypes.c_int]

    def inspect(self, data, capacity=CAPACITY, mode=os.O_RDONLY):
        return self.lib.inspect_fixture(data, len(data), capacity // 512, mode)

    def test_candidate_is_never_permission_to_launch(self):
        clean = header()
        self.assertEqual(self.inspect(clean), CANDIDATE)
        self.assertEqual(self.lib.identify_fixture(), 2)
        for kind in (0, 1, 2):
            self.assertEqual(self.lib.production_worker(kind), -1)
        self.assertEqual(clean, header())

    def test_full_production_admission(self):
        self.lib.admission.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
        with tempfile.TemporaryDirectory() as root:
            absent = Path(root) / "missing"
            self.assertEqual(self.lib.admission(os.fsencode(absent), header()), 10)
            self.assertFalse(absent.exists())

    def test_state_and_features(self):
        for offset, value in [(58, 0), (58, 3), (96, 0x2C6), (96, 0x2CA),
                              (100, 0x1046B), (228, 1), (232, 9), (404, 1)]:
            self.assertEqual(self.inspect(header((offset, value))), UNCLEAN)
        for offset, value in [(72, 1), (76, 0), (92, 0x38), (92, 0x103C), (96, 0x282),
                              (96, 0x102C2), (100, 0x6B), (208, 123), (224, 0), (373, 0)]:
            self.assertEqual(self.inspect(header((offset, value))), UNSUPPORTED)
        for offset, normal in [(92, 0x3C), (96, 0x2C2), (100, 0x46B)]:
            for bit in range(32):
                if not normal & (1 << bit):
                    self.assertNotEqual(self.inspect(header((offset, normal | 1 << bit))), CANDIDATE)

    def test_invalid_or_incomplete_header(self):
        clean = header()
        for length in (0, 1024, 2047, 2048, 4095):
            self.assertEqual(self.inspect(clean[:length]), INVALID)
        for mode in (os.O_WRONLY, os.O_RDWR, -1):
            self.assertEqual(self.inspect(clean, mode=mode), INVALID)
        for offset, value in [(0, 0), (4, 0), (12, 40000), (16, 9000), (20, 1),
                              (32, 0), (40, 0), (56, 0), (88, 0), (336, 0xFFFFFFFF)]:
            self.assertEqual(self.inspect(header((offset, value))), INVALID)
        self.assertEqual(self.inspect(clean, CAPACITY - 512), INVALID)
        self.assertEqual(self.inspect(clean, 2**64), INVALID)
        self.assertEqual(self.inspect(header((104, 0), (108, 0), (112, 0), (116, 0))), INVALID)
        self.assertEqual(self.inspect(header((24, 32))), UNSUPPORTED)
        corrupted = bytearray(clean)
        corrupted[1700] ^= 1
        self.assertEqual(self.inspect(bytes(corrupted)), CHECKSUM_ERROR)
        mixed = bytearray(clean)
        mixed[3:11] = b"NTFS    "
        mixed[510:512] = b"\x55\xaa"
        self.assertEqual(self.inspect(bytes(mixed)), INVALID)

    def test_persistent_restriction_and_reconnect(self):
        unknown, default, restricted = range(3)
        first = header()
        other = header((104, 0xFFEEDDCC))
        key = str(UUID(bytes=first[1128:1144]))
        with tempfile.TemporaryDirectory() as work:
            root = Path(work) / "policy"
            pause = Path(work) / "pause"

            def arrival(start=first, end=None, name=b"disk7s1", identifier=82, fault=0):
                return self.lib.arrival(bytes(root), bytes(pause), start, end or start, name, identifier, fault)

            def remember(value):
                return self.writer.preference(bytes(root), value.encode(), 1, 0)

            self.assertEqual(arrival(), default)
            self.assertFalse(root.exists())
            for invalid in ["", "../not-a-uuid", str(UUID(int=0)), key + "/bad"]:
                self.assertEqual(remember(invalid), unknown)
            self.assertFalse(root.exists())
            self.assertEqual(remember(key.upper()), restricted)
            self.assertEqual(remember(key), restricted)
            self.assertEqual(list(root.iterdir()), [root / key])
            self.assertEqual(arrival(name=b"disk15s3", identifier=900), restricted)
            self.assertEqual(arrival(other), default)
            self.assertEqual(arrival(first, other), unknown)
            self.assertEqual(arrival(first, header((12, 999))), unknown)
            self.assertEqual(arrival(first, header((232, 9))), unknown)
            self.assertEqual(arrival(identifier=0), unknown)
            for problem in (1, 2, 3):
                self.assertEqual(arrival(fault=problem), unknown)
            pause.touch()
            self.assertEqual(arrival(), unknown)
            pause.unlink()
            self.assertEqual(arrival(), restricted)
            self.assertEqual(self.writer.preference(bytes(root), key.encode(), 0, 1), unknown)
            entry = root / key
            entry.chmod(0o755)
            self.assertEqual(arrival(), unknown)
            entry.rmdir()
            entry.symlink_to(work)
            self.assertEqual(arrival(), unknown)
            self.assertEqual(remember(key), unknown)
            saved = root.rename(Path(work) / "saved")
            root.symlink_to(saved)
            self.assertEqual(arrival(), unknown)
            self.assertEqual(remember(key), unknown)

    def test_reopen_and_verify_synthetic_files(self):
        def corrupt(guest, case):
            root = guest.root
            if case == "permissions":
                (root / "source").chmod(0o644)
            elif case == "links":
                (root / "hard").unlink()
                (root / "hard").write_bytes(b"abcdefgh")
            elif case == "interruption":
                (root / ".partial").write_bytes(b"ab")
            else:
                (root / "unrelated").write_bytes(b"damaged")

        for case in ("permissions", "links", "interruption", "low_space"):
            for damaged in (False, True):
                with tempfile.TemporaryDirectory() as work:
                    fixture = SyntheticHandoff(Path(work), header(), CAPACITY,
                       limit=5 if case == "low_space" else None,
                       interrupt_at=2 if case == "interruption" else None)
                    def exchange(stage, *args):
                        if damaged and stage == "linux-verify":
                            corrupt(fixture, case)
                        return fixture(stage, *args)
                    result = simulate(exchange, lambda data, n: self.inspect(data, n) == CANDIDATE,
                                      case, "offline", "synthetic-build")
                    self.assertIs(result, Result.REJECTED if damaged else Result.SIMULATED)
                    self.assertEqual(fixture.index, 4)
                    self.assertEqual(fixture.attempted, dict(low_space=4, interruption=2).get(case, 0))

    def test_dangling_copy_entries_reject_detached_verification(self):
        for case in ("interruption", "low_space"):
            for name in (".partial", "published"):
                with self.subTest(case=case, name=name), tempfile.TemporaryDirectory() as work:
                    fixture = SyntheticHandoff(Path(work), header(), CAPACITY,
                                               limit=5 if case == "low_space" else None,
                                               interrupt_at=2 if case == "interruption" else None)
                    entry = fixture.root / name

                    def exchange(stage, *args):
                        if stage == "linux-verify":
                            entry.symlink_to("missing-target")
                        return fixture(stage, *args)

                    result = simulate(exchange, lambda data, n: self.inspect(data, n) == CANDIDATE,
                                      case, "offline", "synthetic-build")
                    self.assertEqual(fixture.index, 4)
                    self.assertTrue(entry.is_symlink())
                    self.assertFalse(entry.exists())
                    self.assertIs(result, Result.REJECTED)

    def test_installer_and_production_build_hold(self):
        root = Path(__file__).resolve().parents[2] / "scripts/filesystems"
        for name in ("make-installer.sh", "installer/preinstall", "installer/postinstall"):
            # Never run installer or service code, even when the hold is broken.
            path = root / name
            subprocess.run(["/bin/bash", "-n", str(path)], check=True)
            commands = [s for s in path.read_text().splitlines() if s and not s.startswith("#")]
            self.assertEqual(commands[:2], ['echo "Drive installation held pending independent qualification." >&2', "exit 1"])
        with tempfile.TemporaryDirectory() as work:
            binary = Path(work) / "daemon"
            subprocess.run(["clang", "-O2", "-Wall", "-Werror", str(root / "drive-service.c"),
                            "-framework", "DiskArbitration", "-framework", "CoreFoundation",
                            "-framework", "SystemConfiguration", "-framework", "IOKit", "-o", str(binary)], check=True)
            imports = subprocess.check_output(["nm", "-u", str(binary)], text=True).split()
            for symbol in ("_fork", "_execve", "_mkdir", "_mkdirat", "_posix_spawn", "_system", "_mount"):
                self.assertNotIn(symbol, imports)
            for name in ("ntfs-3g", "fuse2fs"):
                self.assertNotIn(name.encode(), binary.read_bytes())

    def test_only_simulated_detached_handoffs(self):
        stages = ["preflight", "linux-seed", "mac-exercise", "linux-verify"]
        cases = {
            "permissions": dict(mode=416, other_user="denied", executable=False),
            "links": dict(hard_links=2, same_inode=True, symlink="relative", outside="unchanged"),
            "low_space": dict(result="ENOSPC", source="intact", unrelated="intact"),
            "interruption": dict(partial="discarded", source="intact", journal="clean"),
        }
        for scenario, observations in cases.items():
            mutations = [(None, {}), ("preflight", {"isolated": 1}), ("preflight", {"physical": True}),
                         ("preflight", {"sharedFolders": True}), ("linux-seed", {"header": header((232, 8))}),
                         ("mac-exercise", {"medium": "swapped"}), ("mac-exercise", {"candidate": "other"}),
                         ("linux-verify", {"simulated": False}), ("linux-verify", {"readOnly": False}), ("linux-verify", {"fsckClean": False})]
            mutations += [(stage, {"detached": False}) for stage in stages]
            mutations += [(stage, {key: None}) for stage in stages[2:] for key in observations]
            for failure, change in mutations:
                calls = []

                def guest(stage, case, run, candidate):
                    calls.append(stage)
                    reply = dict(stage=stage, case=case, run=run, candidate=candidate, simulated=True,
                                 isolated=True, physical=False, sharedFolders=False, detached=True)
                    if stage != "preflight":
                        reply.update(medium="synthetic")
                    if stage == "linux-seed":
                        reply.update(header=header(), capacity=CAPACITY)
                    if stage in stages[2:]:
                        reply.update(observations)
                    if stage == "linux-verify":
                        reply.update(readOnly=True, fsckClean=True)
                    if stage == failure:
                        reply.update(change)
                    return reply

                outcome = simulate(guest, lambda data, n: self.inspect(data, n) == CANDIDATE,
                                   scenario, "offline", "synthetic-build")
                self.assertIs(outcome, Result.REJECTED if failure else Result.SIMULATED)
                self.assertEqual(calls, stages[:stages.index(failure)+1] if failure else stages)


if __name__ == "__main__":
    unittest.main()
