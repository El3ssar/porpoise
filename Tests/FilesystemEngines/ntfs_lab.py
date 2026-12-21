"""In-memory only. No disk images, devices, VM operations, drivers or qualification."""
from enum import Enum
import json

from ntfs_guest_transport import EVENTS, STAGES, GuestTransport, check_reply, decode_events, valid_token


class Result(Enum):
    REJECTED = "rejected"
    SIMULATED = "simulated-only"


def run_case(guest, case, run):
    """Return whether the simulated transcript agrees, never permission to mount."""
    if type(case) is not str or case not in EVENTS or not valid_token(run):
        return False
    subject = None
    try:
        for stage in STAGES:
            reply = guest.exchange(stage, case, run)
            identity = check_reply(reply, stage, case, run)
            if subject is not None and subject != identity:
                return False
            subject = identity
    except (ValueError, TypeError, OSError):
        return False
    return True


# The simulated Mac modifies the default stream only in these exercises.
EXERCISES = {"remount", "sleep", "interruption", "low-space"}


class SyntheticHandoff:
    """One memory-only workload. Each handoff serializes a fresh detached copy."""

    def __init__(self):
        self.medium = None
        self.writes = 0
        self.stages = []
        self.events = []
        self.read_only = False

    def preflight(self, case, run):
        self.stages.append("preflight")
        return [dict(transport="usb-storage", serial=run, detached=True, sharedFolders=[],
                     physicalDevices=[], backing=role + ".raw", guest=role)
                for role in ("windows", "mac")]

    def _exercise(self, case):
        # Model only the ordering and persistence invariants. No native OS calls.
        entries = json.loads(self.medium)
        if case in EXERCISES:
            if case == "low-space":
                self.events.extend(["ENOSPC", "space-recovered"])
            entries["data"] += "-written"
            self.writes += 1
            self.medium = json.dumps(entries, sort_keys=True).encode()
            if case == "interruption":
                self.events.extend(["worker-killed", "restart"])
            else:
                if case == "sleep":
                    self.events.extend(["guest-asleep", "guest-awake"])
                self.events.append("eject")
                if case == "remount":
                    self.events.append("disconnected")
            self.events.append("reconnect")
            if json.loads(self.medium) != entries:
                raise ValueError("Synthetic reconnect lost data")
        elif case == "always-read-only":
            self.read_only = True
            self.events.extend(["override-saved", "eject", "reconnect"])
        else:
            self.events.append({"dirty": "dirty-flag-confirmed", "hibernated": "hibernation-confirmed",
                                "unknown": "ambiguous-identity-injected",
                                "unsupported": "unsupported-feature-confirmed"}[case])

    def exchange(self, stage, case, run):
        self.stages.append(stage)
        challenge = case + "/" + run + "/Porpoise"
        seed = dict(name="Été-文件.txt", data=challenge, ads=challenge + "-stream", acl="owner")
        if stage == "windows-seed":
            self.medium = json.dumps(seed, sort_keys=True).encode()
        elif stage == "mac-exercise":
            if self.medium != json.dumps(seed, sort_keys=True).encode():
                raise ValueError("Wrong simulated seed")
            self._exercise(case)
        elif stage == "windows-verify":
            # Compare the complete detached representation, including metadata,
            # stream and name, without sharing the Mac's decoded object.
            if self.read_only != (case == "always-read-only"):
                raise ValueError("Lost read-only restriction")
            expected = seed.copy()
            if case in EXERCISES:
                expected["data"] = challenge + "-written"
            if self.medium != json.dumps(expected, sort_keys=True).encode() or self.writes != int(case in EXERCISES):
                raise ValueError("Wrong simulated readback")
        else:
            raise ValueError("Unexpected stage")
        events = EVENTS[case] if stage == "windows-seed" else self.events
        raw = json.dumps(dict(case=case, events=events, exit=0)).encode()
        return dict(stage=stage, case=case, run=run, status="ok", isolated=True, virtualOnly=True,
                    noPhysicalPassthrough=True, detached=True, media=run, source="seed", output="result",
                    readOnly=True, events=decode_events(raw, case), match=True)


def simulate(case, run):
    fixture = SyntheticHandoff()
    coordinator = GuestTransport(fixture.preflight, fixture.exchange)
    return Result.SIMULATED if run_case(coordinator, case, run) else Result.REJECTED
