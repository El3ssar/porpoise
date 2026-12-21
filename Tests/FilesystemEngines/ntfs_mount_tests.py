"""Generated files and private temporary policy state. Never opens a device."""
import ctypes as c
import fcntl
import os
from pathlib import Path
import tempfile
import unittest

from ntfs_fixtures import volume_bytes

SERIAL = 0x1122334455667788
REFUSE, READ_ONLY, READ_WRITE = range(3)


class Attachment(c.Structure):
    _fields_ = [("registry", c.c_uint64), ("serial", c.c_uint64), ("eligible", c.c_bool),
                ("exclusive", c.c_bool), ("writable", c.c_bool), ("paused", c.c_bool)]


def attachment():
    return Attachment(78, SERIAL, True, True, True, False)


class Admission(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.store = self.root / "settings"
        self.key = os.fsencode(self.store)
        self.database = self.store / "policy.bin"
        self.media = self.root / "generated"
        self.media.write_bytes(volume_bytes("clean"))
        self.library = lib = c.CDLL(os.environ["M7_POLICY_LIBRARY"])
        lib.ntfs_initialize_policy.argtypes = [c.c_char_p]
        lib.ntfs_save_policy.argtypes = [c.c_char_p, c.c_uint64, c.c_bool]
        lib.ntfs_load_policy.argtypes = [c.c_char_p, c.c_uint64, c.POINTER(c.c_bool)]
        for f in (lib.ntfs_load_policy, lib.ntfs_save_policy, lib.ntfs_initialize_policy):
            f.restype = c.c_bool
        lib.ntfs_discover_fixture.argtypes = [c.c_char_p, c.c_int, Attachment]
        lib.ntfs_discover_fixture.restype = c.c_void_p
        lib.ntfs_forget_fixture.argtypes = [c.c_void_p]
        lib.ntfs_forget_fixture.restype = None
        lib.ntfs_rehearse_mount.argtypes = [c.c_char_p, c.c_void_p, c.c_int, Attachment]
        lib.ntfs_rehearse_mount.restype = c.c_int
        self.assertTrue(lib.ntfs_initialize_policy(self.key))

    def decision(self, before=None, after=None, other=None, mode="rb", change=None, reuse=False):
        with self.media.open("rb") as a:
            d = self.library.ntfs_discover_fixture(self.key, a.fileno(), before or attachment())
            try:
                if change:
                    change()
                with (other or self.media).open(mode) as b:
                    handle = a.fileno() if reuse else b.fileno()
                    result = self.library.ntfs_rehearse_mount(self.key, d, handle, after or attachment())
                    self.assertEqual(self.library.ntfs_rehearse_mount(self.key, d, b.fileno(), attachment()), REFUSE)
                    return result
            finally:
                self.library.ntfs_forget_fixture(d)

    def test_edit_or_preference_change_after_discovery(self):
        def edit():
            stamp = self.media.stat().st_mtime_ns
            os.utime(self.media, ns=(stamp, stamp + 2_000_000_000))
        self.assertEqual(self.decision(change=edit), REFUSE)
        self.assertEqual(self.decision(change=lambda: self.library.ntfs_save_policy(self.key, SERIAL, True)), REFUSE)

    def test_pending_change_blocks_otherwise_valid_store(self):
        (self.store / "pending").mkdir()
        self.assertEqual(self.decision(), REFUSE)
        self.assertFalse(self.library.ntfs_save_policy(self.key, SERIAL, False))

    def test_healthy_policy_is_independent_of_repair(self):
        self.assertEqual(self.decision(), READ_WRITE)
        view = attachment()
        view.writable = False
        self.assertEqual(self.decision(view, view), READ_ONLY)
        self.assertEqual(self.media.read_bytes(), volume_bytes("clean"))

    def test_restrictions_survive_reconnect_and_individual_changes(self):
        for value in (SERIAL, 1, SERIAL+1, 2**64-1):
            self.assertTrue(self.library.ntfs_save_policy(self.key, value, True))
        self.assertFalse(self.library.ntfs_initialize_policy(self.key))
        self.assertFalse(self.library.ntfs_save_policy(self.key, 0, False))
        for value in (1, SERIAL+1):
            self.assertTrue(self.library.ntfs_save_policy(self.key, value, False))
        view = attachment()
        view.registry += 1
        self.assertEqual(self.decision(view, view), READ_ONLY)
        self.assertTrue(self.library.ntfs_save_policy(self.key, SERIAL, False))
        self.assertEqual(self.decision(), READ_WRITE)
        ro = c.c_bool()
        self.assertTrue(self.library.ntfs_load_policy(self.key, 2**64-1, c.byref(ro)))
        self.assertTrue(ro.value)

    def test_mismatch_and_uncertain_media_refused(self):
        for kind in ("dirty", "unsupported", "hibernated", "backup"):
            self.media.write_bytes(volume_bytes(kind))
            self.assertEqual(self.decision(), REFUSE, kind)
        self.media.write_bytes(b"NTFS")
        self.assertEqual(self.decision(), REFUSE)

    def test_pause_busy_disconnect_and_identity_change(self):
        for field in ("registry", "serial", "eligible", "exclusive", "writable", "paused"):
            view = attachment()
            setattr(view, field, not getattr(view, field))
            self.assertEqual(self.decision(after=view), REFUSE, field)
            self.assertEqual(self.decision(before=view), REFUSE, field)
        view = attachment()
        view.serial += 1
        self.assertEqual(self.decision(view, view), REFUSE)

    def test_equal_bytes_at_new_identity_and_writable_descriptors_refused(self):
        replacement = self.root / "replacement"
        replacement.write_bytes(self.media.read_bytes())
        self.assertEqual(self.decision(other=replacement), REFUSE)
        self.assertEqual(self.decision(mode="r+b"), REFUSE)
        self.assertEqual(self.decision(reuse=True), REFUSE)
        os.link(self.media, self.root / "alias")
        self.assertEqual(self.decision(), REFUSE)

    def test_unavailable_policy_never_relaxes_access(self):
        self.assertTrue(self.library.ntfs_save_policy(self.key, SERIAL, True))
        saved = self.database.read_bytes()
        for data in (b"", saved[:-1], saved + b"!", saved[:32]+bytes([saved[32]^1])+saved[33:]):
            self.database.write_bytes(data)
            self.assertEqual(self.decision(), REFUSE)
            self.assertFalse(self.library.ntfs_save_policy(self.key, SERIAL, False))
        self.database.unlink()
        self.assertEqual(self.decision(), REFUSE)
        self.assertFalse(self.library.ntfs_initialize_policy(self.key))

    def test_busy_or_untrusted_store_refuses(self):
        self.store.chmod(0o755)
        self.assertEqual(self.decision(), REFUSE)
        self.store.chmod(0o700)
        fd = os.open(self.store, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertEqual(self.decision(), REFUSE)
            self.assertFalse(self.library.ntfs_save_policy(self.key, SERIAL, True))
        finally:
            os.close(fd)
        other = self.root / "other"
        self.database.rename(other)
        self.database.symlink_to(other)
        self.assertEqual(self.decision(), REFUSE)
        self.database.unlink()
        os.mkfifo(self.database)
        self.assertEqual(self.decision(), REFUSE)
