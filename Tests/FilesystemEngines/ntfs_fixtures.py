"""Deterministic, partial NTFS structures for offline diagnosis only."""
from struct import pack, pack_into

SECTOR = 512
CLUSTER = 4096
RECORD = 1024
# Leave independent relocation space after each stream.
MFT, MIRROR, LOG, SLEEP = 4, 32, 48, 80
LOG_PAGES = 6
ROOT_SEQUENCE = 7
FILE_SEQUENCE = 9


def padded(data):
    return data + bytes(-len(data) % 8)


def protect(block, offset):
    """Save each sector trailer in the update sequence array."""
    count = len(block) // SECTOR + 1
    pack_into("<HH", block, 4, offset, count)
    marker = b"\x31\xa5"
    block[offset:offset+2] = marker
    for i in range(1, count):
        end = i * SECTOR
        pos = offset + 2*i
        block[pos:pos+2] = block[end-2:end]
        block[end-2:end] = marker
    return block


def resident(tag, value, name=""):
    encoded = name.encode("utf-16le")
    offset = 24 + len(encoded)
    attr = padded(bytearray(offset + len(value)))
    pack_into("<IIBBHHHIH", attr, 0, tag, len(attr), 0, len(name),
              24 if name else 0, 0, 0, len(value), offset)
    attr[24:offset] = encoded
    attr[offset:offset+len(value)] = value
    return attr


def data_run(lcn, count):
    attr = bytearray(72)
    pack_into("<IIB", attr, 0, 0x80, len(attr), 1)
    pack_into("<QQH", attr, 16, 0, count-1, 64)
    size = count * CLUSTER
    pack_into("<QQQ", attr, 40, size, size, size)
    pack_into("<BBiB", attr, 64, 0x41, count, lcn, 0)
    return attr


def file_record(number, sequence, *attributes):
    block = bytearray(RECORD)
    block[:4] = b"FILE"
    cursor = 56
    pack_into("<HHHH", block, 16, sequence, 1, cursor, 3 if number == 5 else 1)
    pack_into("<H", block, 40, len(attributes))
    pack_into("<I", block, 44, number)
    for instance, attr in enumerate(attributes):
        pack_into("<H", attr, 14, instance)
        block[cursor:cursor+len(attr)] = attr
        cursor += len(attr)
    pack_into("<I", block, cursor, 0xffffffff)
    pack_into("<II", block, 24, cursor+8, RECORD)
    return protect(block, 48)


def index_root(key):
    entries = b""
    if key:
        reference = 24 | FILE_SEQUENCE << 48
        entries = padded(pack("<QHHHH", reference, 16+len(padded(key)), len(key), 0, 0) + key)
    entries += pack("<QHHHH", 0, 16, 0, 2, 0)
    end = 16 + len(entries)
    value = pack("<IIII", 0x30, 1, CLUSTER, 1)
    value += pack("<IIII", 16, end, end+16, 0) + entries + bytes(16)
    return resident(0x90, value, "$I30")


def restart_page():
    block = bytearray(CLUSTER)
    size = LOG_PAGES * CLUSTER
    area = 56
    pack_into("<4s12xIIHHH", block, 0, b"RSTR", CLUSTER, CLUSTER, area, 1, 1)
    pack_into("<HHHHIHHQIHH", block, area+8, 1, 0xffff, 0, 2,
              67-size.bit_length(), 208, 48, size, 0, 48, 64)
    client = area + 48
    pack_into("<HH", block, client+16, 0xffff, 0xffff)
    pack_into("<I8s", block, client+28, 8, "NTFS".encode("utf-16le"))
    return protect(block, 32)


def volume_bytes(kind):
    if kind not in ("clean", "dirty", "unsupported", "hibernated", "backup"):
        raise ValueError(kind)
    image = bytearray(256 * CLUSTER)
    boot = bytearray(SECTOR)
    pack_into("<3s8sHB", boot, 0, b"\xeb\x52\x90", b"NTFS    ", SECTOR, 8)
    boot[21] = 0xf8
    pack_into("<QQQb3xB3xQ", boot, 40, len(image)//SECTOR-1, MFT, MIRROR,
              -10, 1, 0x1122334455667788)
    boot[-2:] = b"\x55\xaa"
    image[:SECTOR] = image[-SECTOR:] = boot
    if kind == "backup":
        image[-2:] = bytes(2)

    def put(number, sequence, *attrs):
        pos = MFT * CLUSTER + number * RECORD
        image[pos:pos+RECORD] = file_record(number, sequence, *attrs)

    bitmap = 0x2f
    key = b""
    if kind == "hibernated":
        bitmap |= 1 << 24
        parent = 5 | ROOT_SEQUENCE << 48
        key = pack("<Q32xQQII BB", parent, CLUSTER, CLUSTER, 0x06, 0, 12, 1)
        key += "hiberfil.sys".encode("utf-16le")
        put(24, FILE_SEQUENCE, resident(0x30, key), data_run(SLEEP, 1))
        image[SLEEP*CLUSTER:SLEEP*CLUSTER+4] = b"hibr"

    version = (4, 0) if kind == "unsupported" else (3, 1)
    info = pack("<8xBBH", *version, kind == "dirty")
    put(0, 1, data_run(MFT, 8), resident(0xb0, pack("<I", bitmap)))
    put(1, 2, data_run(MIRROR, 1))
    put(2, 3, data_run(LOG, LOG_PAGES))
    put(3, 4, resident(0x70, info))
    put(5, ROOT_SEQUENCE, index_root(key))
    image[MIRROR*CLUSTER:(MIRROR+1)*CLUSTER] = image[MFT*CLUSTER:(MFT+1)*CLUSTER]
    image[LOG*CLUSTER:(LOG+2)*CLUSTER] = restart_page() * 2
    return bytes(image)
