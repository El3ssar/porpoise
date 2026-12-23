"""Offline-only ext4 exercise. No device or guest transport, no qualification."""
from enum import Enum
import errno
import os
import stat


class Result(Enum):
    REJECTED = "rejected"
    SIMULATED = "simulated-only"


# Only the affected member is expected to change on the future Mac test copy.
# Keep the expected observations separate from the transport.
OBSERVATIONS = {
    "permissions": {"mode": 0o640, "other_user": "denied", "executable": False},
    "links": {"hard_links": 2, "same_inode": True, "symlink": "relative", "outside": "unchanged"},
    "interruption": {"partial": "discarded", "source": "intact", "journal": "clean"},
    "low_space": {"result": "ENOSPC", "source": "intact", "unrelated": "intact"},
}


def simulate(exchange, screen, case, run, candidate):
    """Check a detached handoff between simulated Linux and Mac guests.

    No endpoint, path or process is accepted. A successful transcript is never
    evidence of real IO or a release authorization.
    """
    if case not in OBSERVATIONS or any(type(v) is not str or not v for v in (run, candidate)):
        return Result.REJECTED
    common = dict(case=case, run=run, candidate=candidate, simulated=True,
                  isolated=True, physical=False, sharedFolders=False, detached=True)

    def matches(reply, stage, **fields):
        expected = dict(common, stage=stage, **fields)
        if type(reply) is not dict or set(reply) != set(expected):
            return False
        return all(type(reply[k]) is type(v) and reply[k] == v for k, v in expected.items())

    def request(stage, **fields):
        return matches(exchange(stage, case, run, candidate), stage, **fields)

    try:
        if not request("preflight"):
            return Result.REJECTED
        seed = exchange("linux-seed", case, run, candidate)
        if type(seed) is not dict:
            return Result.REJECTED
        header, capacity, medium = (seed.get(k) for k in ("header", "capacity", "medium"))
        if (type(header) is not bytes or len(header) != 4096 or
                type(capacity) is not int or not 0 < capacity < 2**64 or capacity % 512 or
                type(medium) is not str or not medium):
            return Result.REJECTED
        if not matches(seed, "linux-seed", header=header, capacity=capacity, medium=medium):
            return Result.REJECTED
        if screen(header, capacity) is not True:
            return Result.REJECTED
        if not request("mac-exercise", medium=medium, **OBSERVATIONS[case]):
            return Result.REJECTED
        if not request("linux-verify", medium=medium, readOnly=True, fsckClean=True,
                       **OBSERVATIONS[case]):
            return Result.REJECTED
    except (OSError, ValueError):
        return Result.REJECTED
    return Result.SIMULATED


class SyntheticHandoff:
    """One disposable fixture, no real guest, disk, user, mount or fsck.

    Only the data directory lives in the temporary filesystem. Access as
    another user, finite capacity, cancellation and journal state are modeled.
    Linux verification reopens the fixture and inspects the resulting entries.
    """
    def __init__(self, scratch, header, capacity, *, limit=None, interrupt_at=None):
        self.root = scratch / "medium"
        self.header, self.capacity = header, capacity
        self.limit, self.interrupt_at = limit, interrupt_at
        self.pending = False
        self.attempted = 0
        self.error = None
        self.index = 0
        self.session = None

    def _seed(self):
        self.root.mkdir(mode=0o700)
        source = self.root / "source"
        source.write_bytes(b"abcdefgh")
        source.chmod(0o600)
        (self.root / "unrelated").write_bytes(b"retain")
        (self.root.parent / "outside").write_bytes(b"outside")

    def _copy(self):
        stage = self.root / ".partial"
        self.pending = True
        try:
            with (self.root / "source").open("rb") as source, stage.open("xb") as out:
                while block := source.read(2):
                    if self.interrupt_at is not None and self.attempted >= self.interrupt_at:
                        raise InterruptedError(errno.EINTR, "synthetic interruption")
                    if self.limit is not None and self.attempted + len(block) > self.limit:
                        raise OSError(errno.ENOSPC, "synthetic capacity")
                    self.attempted += out.write(block)
            stage.rename(self.root / "published")
        except OSError as error:
            if error.errno not in (errno.ENOSPC, errno.EINTR):
                raise
            self.error = error.errno
        finally:
            stage.unlink(missing_ok=True)
            self.pending = False

    def _copy_paths_clear(self):
        # Only ENOENT proves absence. A dangling link is still a directory entry.
        for name in (".partial", "published"):
            try:
                (self.root / name).lstat()
            except FileNotFoundError:
                continue
            return False
        return True

    def _observe(self, case):
        source = self.root / "source"
        info = source.lstat()
        if not stat.S_ISREG(info.st_mode):
            raise ValueError("unexpected source type")
        if case == "permissions":
            mode = stat.S_IMODE(info.st_mode)
            return dict(mode=mode, other_user="allowed" if mode & 4 else "denied",
                        executable=bool(mode & 0o111))
        if case == "links":
            other = (self.root / "hard").lstat()
            target = os.readlink(self.root / "link")
            outside = (self.root.parent / "outside").read_bytes()
            return dict(hard_links=info.st_nlink, same_inode=os.path.samestat(info, other),
                        symlink="relative" if target == "source" else "unexpected",
                        outside="unchanged" if outside == b"outside" else "changed")
        if not self.attempted or not self._copy_paths_clear():
            raise ValueError("failed operation published or left partial data")
        state = "intact" if source.read_bytes() == b"abcdefgh" else "changed"
        if case == "interruption":
            return dict(partial="discarded" if self.error == errno.EINTR else "unexpected",
                        source=state, journal="dirty" if self.pending else "clean")
        unrelated = (self.root / "unrelated").read_bytes()
        return dict(result=errno.errorcode.get(self.error), source=state,
                    unrelated="intact" if unrelated == b"retain" else "changed")

    def __call__(self, stage, case, run, candidate):
        order = ("preflight", "linux-seed", "mac-exercise", "linux-verify")
        if self.index >= len(order) or order[self.index] != stage:
            raise ValueError("out of order or replayed")
        if self.index == 0:
            self.session = (case, run, candidate)
        if self.session != (case, run, candidate):
            raise ValueError("fixture changed")
        self.index += 1
        reply = dict(stage=stage, case=case, run=run, candidate=candidate, simulated=True,
                     isolated=True, physical=False, sharedFolders=False, detached=True)
        if stage == "preflight":
            return reply
        if stage == "linux-seed":
            self._seed()
            self.medium = self.root.stat()
            reply.update(header=self.header, capacity=self.capacity)
        current = self.root.lstat()
        reply.update(medium=f"{current.st_dev}:{current.st_ino}")
        if (current.st_dev, current.st_ino) != (self.medium.st_dev, self.medium.st_ino):
            raise ValueError("medium changed")
        if stage == "mac-exercise":
            if case == "links":
                os.link(self.root / "source", self.root / "hard")
                (self.root / "link").symlink_to("source")
            elif case == "permissions":
                (self.root / "source").chmod(0o640)
            else:
                self._copy()
        if stage in ("mac-exercise", "linux-verify"):
            reply.update(self._observe(case))
        if stage == "linux-verify":
            # Simulated consistency signal only. Never invoke a filesystem checker.
            reply.update(readOnly=True, fsckClean=not self.pending and self._copy_paths_clear())
        return reply
