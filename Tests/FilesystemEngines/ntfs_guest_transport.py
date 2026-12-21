"""Pure NTFS transcript checks. Only caller-supplied simulations, never guest IO."""
import json
import re


# Ordered observations for non-repair scenarios. Unknown scenarios fail closed.
EVENTS = {
    "remount": ("eject", "disconnected", "reconnect"),
    "sleep": ("guest-asleep", "guest-awake", "eject", "reconnect"),
    "interruption": ("worker-killed", "restart", "reconnect"),
    "low-space": ("ENOSPC", "space-recovered", "eject", "reconnect"),
    "dirty": ("dirty-flag-confirmed",),
    "hibernated": ("hibernation-confirmed",),
    "unsupported": ("unsupported-feature-confirmed",),
    "unknown": ("ambiguous-identity-injected",),
    "always-read-only": ("override-saved", "eject", "reconnect"),
}
STAGES = ("preflight", "windows-seed", "mac-exercise", "windows-verify")


def valid_token(value):
    return type(value) is str and re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}", value) is not None


def _unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("Repeated field")
        result[key] = value
    return result


def decode_events(raw, case):
    """Decode a single bounded UTF-8 event record. Native success is not qualification."""
    if type(raw) is not bytes or not 0 < len(raw) <= 4096 or type(case) is not str or case not in EVENTS:
        raise ValueError("Unexpected event input")
    try:
        row = json.loads(raw.decode("utf-8"), object_pairs_hook=_unique)
    except RecursionError as exc:
        raise ValueError("Nested event record") from exc
    if (type(row) is not dict or set(row) != {"case", "events", "exit"} or
            row["case"] != case or type(row["exit"]) is not int or row["exit"] != 0 or
            row["events"] != list(EVENTS[case])):
        raise ValueError("Inconsistent event record")
    return row["events"]


def validate_guest(row, run):
    fields = {"transport", "serial", "detached", "sharedFolders", "physicalDevices", "backing", "guest"}
    return (type(row) is dict and set(row) == fields and valid_token(run) and
            row["transport"] == "usb-storage" and row["serial"] == run and row["detached"] is True and
            row["sharedFolders"] == [] and row["physicalDevices"] == [] and
            row["guest"] in ("windows", "mac") and type(row["backing"]) is str and
            re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_-]{0,119}\.raw", row["backing"]) is not None)


def check_reply(reply, stage, case, run):
    """Validate all fields, including isolation assertions at each handoff."""
    expected = dict(stage=stage, case=case, run=run, status="ok", isolated=True, virtualOnly=True,
                    noPhysicalPassthrough=True, detached=True, readOnly=True, match=True,
                    events=list(EVENTS[case]))
    if (type(reply) is not dict or set(reply) != set(expected) | {"media", "source", "output"} or
            not all(type(reply[k]) is type(v) and reply[k] == v for k, v in expected.items()) or
            not all(valid_token(reply[k]) for k in ("media", "source", "output")) or
            reply["source"].lower() == reply["output"].lower()):
        raise ValueError("Invalid handoff")
    return reply["media"], reply["source"], reply["output"]


class GuestTransport:
    """Single-use coordinator for two injected simulator callbacks. No system adapter."""

    def __init__(self, preflight, exchange):
        self._preflight = preflight
        self._exchange = exchange
        self._index = 0
        self._subject = None

    def exchange(self, stage, case, run):
        index = self._index
        self._index = len(STAGES)  # No retry or re-entry after a failed handoff.
        if (index >= len(STAGES) or stage != STAGES[index] or type(case) is not str or
                case not in EVENTS or not valid_token(run)):
            raise ValueError("Unexpected scenario or stage")
        if index == 0:
            guests = self._preflight(case, run)
            if (type(guests) is not list or len(guests) != 2 or
                    not all(validate_guest(row, run) for row in guests) or
                    {row["guest"] for row in guests} != {"mac", "windows"} or
                    len({row["backing"].lower() for row in guests}) != 2):
                raise ValueError("Unsafe synthetic topology")
            self._subject = (case, run)
            reply = dict(stage=stage, case=case, run=run, status="ok", isolated=True, virtualOnly=True,
                         noPhysicalPassthrough=True, detached=True, media=run, source="seed", output="result",
                         readOnly=True, events=list(EVENTS[case]), match=True)
        else:
            if (case, run) != self._subject:
                raise ValueError("Changed subject")
            reply = self._exchange(stage, case, run)
            if check_reply(reply, stage, case, run) != (run, "seed", "result"):
                raise ValueError("Changed medium")
        self._index = index + 1
        return reply
