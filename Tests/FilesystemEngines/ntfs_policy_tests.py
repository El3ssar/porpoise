"""Offline checks against the C library built by the policy driver."""
import ctypes
import os
import struct
import tempfile
import unittest

from ntfs_fixtures import CLUSTER, FILE_SEQUENCE, LOG, LOG_PAGES, MFT, MIRROR, RECORD, volume_bytes

UNKNOWN, HEALTHY, DIRTY, HIBERNATED, UNSUPPORTED, BAD_BACKUP_BOOT = range(6)
REFUSE, READ_ONLY, READ_WRITE = range(3)


def restart_clients(image):
    for page in (LOG * CLUSTER, (LOG + 1) * CLUSTER):
        area = page + struct.unpack_from("<H", image, page + 24)[0]
        client = area + struct.unpack_from("<H", image, area + 22)[0]
        yield area, client


class Facts(ctypes.Structure):
    _fields_ = [("health", ctypes.c_int)] + [
        (field, ctypes.c_bool) for field in (
            "eligible", "identity_verified", "exclusive", "stable",
            "read_safe", "writable", "paused", "always_read_only", "repair_safe"
        )
    ]


class PolicyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.library = ctypes.CDLL(os.environ["M7_POLICY_LIBRARY"])
        cls.library.ntfs_decide.argtypes = [Facts]
        cls.library.ntfs_decide.restype = ctypes.c_int
        cls.library.ntfs_diagnose_fd.argtypes = [ctypes.c_int, ctypes.c_uint64]
        cls.library.ntfs_diagnose_fd.restype = ctypes.c_int
        cls.clean = volume_bytes("clean")

    def setUp(self):
        self.facts = Facts(HEALTHY, True, True, True, True, True, True, False, False, False)

    def diagnose(self, image):
        with tempfile.TemporaryFile() as medium:
            medium.write(image)
            medium.seek(7)
            result = self.library.ntfs_diagnose_fd(medium.fileno(), len(image))
            self.assertEqual(os.lseek(medium.fileno(), 0, os.SEEK_CUR), 7)
            medium.seek(0)
            self.assertEqual(medium.read(), image)
            return result

    def test_clean(self):
        self.assertEqual(self.diagnose(self.clean), HEALTHY)
        self.assertEqual(self.library.ntfs_decide(self.facts), READ_WRITE)

    def test_read_only(self):
        self.facts.always_read_only = True
        self.assertEqual(self.library.ntfs_decide(self.facts), READ_ONLY)

    def test_stale_identity(self):
        self.facts.identity_verified = False
        self.assertEqual(self.library.ntfs_decide(self.facts), REFUSE)

    def test_dirty(self):
        self.assertEqual(self.diagnose(volume_bytes("dirty")), DIRTY)

    def test_hibernated(self):
        self.assertEqual(self.diagnose(volume_bytes("hibernated")), HIBERNATED)

    def test_hibernation_record_relocation(self):
        source = volume_bytes("hibernated")
        mft = MFT * CLUSTER
        root = mft + 5 * RECORD
        original = mft + 24 * RECORD
        reference = source.index(struct.pack("<Q", 24 | FILE_SEQUENCE << 48),
                                 root, root + RECORD)
        bitmap = source.index(struct.pack("<I", 0x2f | 1 << 24), mft, mft + RECORD) - mft

        for number in (4, 6, 11, 15, 16, 23, 25, 31):
            image = bytearray(source)
            target = mft + number * RECORD
            image[target:target + RECORD] = source[original:original + RECORD]
            image[original:original + RECORD] = bytes(RECORD)
            struct.pack_into("<I", image, target + 44, number)
            struct.pack_into("<Q", image, reference, number | FILE_SEQUENCE << 48)
            for base in (mft, MIRROR * CLUSTER):
                struct.pack_into("<I", image, base + bitmap, 0x2f | 1 << number)

            for missing in (False, True):
                with self.subTest(number=number, missing=missing):
                    if missing:
                        image[-2:] = bytes(2)
                    self.assertEqual(self.diagnose(image), UNKNOWN if number < 24 else HIBERNATED)

    def test_matching_invalid_hibernation_attributes(self):
        image = bytearray(volume_bytes("hibernated"))
        mft = struct.unpack_from("<Q", image, 48)[0] * 4096
        filename = "hiberfil.sys".encode("utf-16le")
        keys = []
        for number in (5, 24):
            record = mft + number * 1024
            key = image.index(filename, record, record + 510) - 66
            self.assertEqual(struct.unpack_from("<II", image, key + 56), (0x06, 0))
            keys.append(key)

        for missing in (False, True):
            if missing:
                image[-2:] = bytes(2)
            self.assertEqual(self.diagnose(image), HIBERNATED)
            for flags, tag in ((0x16, 0), (0x10000006, 0), (0x806, 0), (0x06, 1)):
                with self.subTest(missing=missing, flags=hex(flags), tag=tag):
                    changed = image.copy()
                    for key in keys:
                        struct.pack_into("<II", changed, key + 56, flags, tag)
                    self.assertEqual(self.diagnose(changed), UNKNOWN)

    def test_unsupported(self):
        self.assertEqual(self.diagnose(volume_bytes("unsupported")), UNSUPPORTED)

    def test_truncated(self):
        self.assertEqual(self.diagnose(self.clean[:511]), UNKNOWN)

    def test_partial_record(self):
        mft = struct.unpack_from("<Q", self.clean, 48)[0] * 4096
        self.assertEqual(self.diagnose(self.clean[:mft+511]), UNKNOWN)

    def test_unaligned_volume_used_size(self):
        for kind in ("clean", "backup"):
            with self.subTest(kind=kind):
                image = bytearray(volume_bytes(kind))
                for lcn in struct.unpack_from("<QQ", image, 48):
                    offset = lcn * 4096 + 3 * 1024 + 24
                    self.assertEqual(struct.unpack_from("<I", image, offset)[0], 104)
                    struct.pack_into("<I", image, offset, 103)
                self.assertEqual(self.diagnose(image), UNKNOWN)

    def test_conflict(self):
        image = bytearray(self.clean)
        image[-512+256] ^= 1
        self.assertEqual(self.diagnose(image), UNKNOWN)

    def test_backup(self):
        self.assertEqual(self.diagnose(volume_bytes("backup")), BAD_BACKUP_BOOT)
        self.facts.health = BAD_BACKUP_BOOT
        self.assertEqual(self.library.ntfs_decide(self.facts), REFUSE)

    def test_independent_safety_facts(self):
        self.facts.read_safe = False
        self.assertEqual(self.library.ntfs_decide(self.facts), REFUSE)
        self.facts.read_safe = True
        self.facts.repair_safe = True
        self.assertEqual(self.library.ntfs_decide(self.facts), REFUSE)

    def test_restart_log_open_count_agreement(self):
        for kind, expected in (("clean", HEALTHY), ("backup", BAD_BACKUP_BOOT)):
            with self.subTest(kind=kind):
                image = bytearray(volume_bytes(kind))
                first, second = [area + 40 for area, _ in restart_clients(image)]
                for mask in (1, 0x01000000):
                    count = struct.unpack_from("<I", image, first)[0] ^ mask
                    struct.pack_into("<I", image, second, count)
                    self.assertEqual(self.diagnose(image), UNKNOWN)
                    struct.pack_into("<I", image, first, count)
                    self.assertEqual(self.diagnose(image), expected)

    def test_client_sequence_agreement(self):
        for kind, expected in (("clean", HEALTHY), ("backup", BAD_BACKUP_BOOT)):
            with self.subTest(kind=kind):
                image = bytearray(volume_bytes(kind))
                first, second = [client + 20 for _, client in restart_clients(image)]
                for mask in (1, 0x100):
                    sequence = struct.unpack_from("<H", image, first)[0] ^ mask
                    struct.pack_into("<H", image, second, sequence)
                    self.assertEqual(self.diagnose(image), UNKNOWN)
                    struct.pack_into("<H", image, first, sequence)
                    self.assertEqual(self.diagnose(image), expected)

    def test_oldest_client_lsn_agreement(self):
        previous = (4 * CLUSTER + 64) // 8
        current = (5 * CLUSTER + 64) // 8
        for kind, expected in (("clean", HEALTHY), ("backup", BAD_BACKUP_BOOT)):
            with self.subTest(kind=kind):
                image = bytearray(volume_bytes(kind))
                clients = []
                for area, client in restart_clients(image):
                    struct.pack_into("<Q", image, area, current)
                    struct.pack_into("<QQ", image, client, previous, current)
                    clients.append(client)
                self.assertEqual(self.diagnose(image), expected)
                struct.pack_into("<Q", image, clients[1], current)
                self.assertEqual(self.diagnose(image), UNKNOWN)
                struct.pack_into("<Q", image, clients[0], current)
                self.assertEqual(self.diagnose(image), expected)

    def test_initial_lsn_requires_empty_last_record(self):
        for kind, expected in (("clean", HEALTHY), ("backup", BAD_BACKUP_BOOT)):
            with self.subTest(kind=kind):
                image = bytearray(volume_bytes(kind))
                self.assertEqual(self.diagnose(image), expected)
                for area, client in restart_clients(image):
                    self.assertEqual(struct.unpack_from("<Q", image, area)[0], 0)
                    self.assertEqual(struct.unpack_from("<QQ", image, client), (0, 0))
                    struct.pack_into("<I", image, area + 32, 64)
                self.assertEqual(self.diagnose(image), UNKNOWN)

    def test_last_lsn_data_length_agreement(self):
        current = (4 * CLUSTER + 64) // 8
        for kind, expected in (("clean", HEALTHY), ("backup", BAD_BACKUP_BOOT)):
            with self.subTest(kind=kind):
                image = bytearray(volume_bytes(kind))
                lengths = []
                for area, client in restart_clients(image):
                    struct.pack_into("<Q", image, area, current)
                    struct.pack_into("<QQ", image, client, current, current)
                    lengths.append(area + 32)
                    struct.pack_into("<I", image, area + 32, 64)
                self.assertEqual(self.diagnose(image), expected)
                struct.pack_into("<I", image, lengths[1], 128)
                self.assertEqual(self.diagnose(image), UNKNOWN)
                struct.pack_into("<I", image, lengths[0], 128)
                self.assertEqual(self.diagnose(image), expected)

    def test_last_lsn_data_length_capacity(self):
        current = (4 * CLUSTER + 64) // 8
        max_data = (LOG_PAGES - 4) * (CLUSTER - 64) - 48
        for kind, expected in (("clean", HEALTHY), ("backup", BAD_BACKUP_BOOT)):
            image = bytearray(volume_bytes(kind))
            for area, client in restart_clients(image):
                struct.pack_into("<Q", image, area, current)
                struct.pack_into("<QQ", image, client, current, current)
            for length in (max_data, max_data + 1, LOG_PAGES * CLUSTER):
                with self.subTest(kind=kind, length=length):
                    for area, _ in restart_clients(image):
                        struct.pack_into("<I", image, area + 32, length)
                    self.assertEqual(self.diagnose(image), expected if length == max_data else UNKNOWN)

    def test_sparse_log_with_missing_signature(self):
        image = bytearray(volume_bytes("backup"))
        for field in (48, 56):
            log = struct.unpack_from("<Q", image, field)[0] * 4096 + 2048
            attr = struct.unpack_from("<H", image, log+20)[0]
            struct.pack_into("<H", image, log+attr+12, 0x8000)
        self.assertEqual(self.diagnose(image), UNKNOWN)
