"""Pure in-memory tests. Run with python3 -B Tests/FilesystemEngines/ntfs_lab_tests.py."""
import json
import unittest

from ntfs_guest_transport import EVENTS, STAGES, GuestTransport, decode_events, validate_guest
from ntfs_lab import EXERCISES, Result, SyntheticHandoff, run_case, simulate


class OfflineLab(unittest.TestCase):
    def test_synthetic_cases_never_qualify(self):
        self.assertEqual(len(EVENTS), 9)
        for case in EVENTS:
            with self.subTest(case=case):
                sim = SyntheticHandoff()
                self.assertTrue(run_case(GuestTransport(sim.preflight, sim.exchange), case, "trial"))
                self.assertEqual(sim.stages, list(STAGES))
                self.assertEqual(sim.writes, int(case in EXERCISES))
                self.assertEqual(sim.events, list(EVENTS[case]))
                self.assertIs(simulate(case, "trial"), Result.SIMULATED)
        for case in ("", "repair", "failed-backup", "declined", None, {}, "other"):
            self.assertIs(simulate(case, "trial"), Result.REJECTED)
        for run in ("", "a" * 129, "z\n", "../trial", False):
            self.assertIs(simulate("remount", run), Result.REJECTED)

    def test_plain_exchange_contract(self):
        class Guest:
            def exchange(self, stage, case, run):
                return dict(stage=stage, case=case, run=run, status="ok", isolated=True,
                            virtualOnly=True, noPhysicalPassthrough=True, detached=True,
                            media="fixture", source="seed", output="result", readOnly=True,
                            events=list(EVENTS[case]), match=True)

        for case in EVENTS:
            self.assertIs(run_case(Guest(), case, "offline"), True)
            calls = []

            def preflight(scenario, run):
                calls.append("preflight")
                return SyntheticHandoff().preflight(scenario, run)

            def exchange(stage, scenario, run):
                calls.append(stage)
                reply = Guest().exchange(stage, scenario, run)
                reply["media"] = run
                return reply

            self.assertIs(run_case(GuestTransport(preflight, exchange), case, "offline"), True)
            self.assertEqual(calls, list(STAGES))

    def test_strict_decoder(self):
        for case, events in EVENTS.items():
            reply = dict(case=case, events=list(events), exit=0)
            raw = json.dumps(reply).encode()
            self.assertEqual(decode_events(raw, case), list(events))
            for invalid in [b"", b"\xff", b"[]", b"{}", raw + raw, raw + b" " * 4096,
                            b"[" * 1500 + b"]" * 1500, raw.replace(b'"exit": 0', b'"exit": 1, "exit": 0'),
                            raw.replace(b'"case":', b'"case": "stale", "case":')]:
                with self.assertRaises(ValueError):
                    decode_events(invalid, case)
            for change in ({"case": "stale"}, {"extra": True}, {"exit": False}, {"exit": 0.0},
                           {"exit": 1}, {"events": []}, {"events": [*events, events[-1]]},
                           {"events": " ".join(events)}):
                with self.assertRaises(ValueError):
                    decode_events(json.dumps({**reply, **change}).encode(), case)

    def test_topology_refuses_without_guest_activity(self):
        fixture = SyntheticHandoff()
        windows, mac = fixture.preflight("remount", "trial")
        self.assertTrue(validate_guest(windows, "trial"))
        for key, value in [("transport", "usb-host"), ("serial", "other"), ("detached", 1),
                           ("physicalDevices", ["drive"]), ("sharedFolders", ["home"]),
                           ("backing", "WINDOWS.raw"), ("backing", "/dev/disk1"),
                           ("backing", "../other.raw"), ("guest", "windows"), ("unknown", False)]:
            calls = []
            guests = [windows, {**mac, key: value}]
            controller = GuestTransport(lambda *_: guests, lambda *args: calls.append(args))
            self.assertFalse(run_case(controller, "remount", "trial"))
            self.assertFalse(calls)

    def test_stage_faults_stop_immediately(self):
        for stage in STAGES:
            for field, value in [("stage", "stale"), ("case", "other"), ("run", "other"),
                                 ("status", "error"), ("isolated", 1), ("virtualOnly", False),
                                 ("noPhysicalPassthrough", False), ("detached", False),
                                 ("readOnly", 1), ("events", []), ("match", False), ("unexpected", True)]:
                sim = SyntheticHandoff()
                controller = GuestTransport(sim.preflight, sim.exchange)

                class Fault:
                    def exchange(self, step, case, run):
                        reply = controller.exchange(step, case, run)
                        if step == stage:
                            reply[field] = value
                        return reply

                self.assertFalse(run_case(Fault(), "sleep", "trial"))
                self.assertEqual(sim.stages, list(STAGES[:STAGES.index(stage) + 1]))

    def test_replay_and_substitution(self):
        for key in ["media", "source", "output"]:
            sim = SyntheticHandoff()

            def swap(stage, case, run):
                reply = sim.exchange(stage, case, run)
                if stage == "mac-exercise":
                    reply[key] = "changed"
                return reply

            controller = GuestTransport(sim.preflight, swap)
            self.assertFalse(run_case(controller, "remount", "trial"))
            self.assertFalse(run_case(controller, "remount", "trial"))
            self.assertEqual(sim.stages, list(STAGES[:3]))
        sim = SyntheticHandoff()
        controller = GuestTransport(sim.preflight, sim.exchange)
        self.assertTrue(run_case(controller, "remount", "trial"))
        self.assertFalse(run_case(controller, "remount", "trial"))
        self.assertEqual(sim.stages, list(STAGES))

    def test_windows_reopens_detached_state(self):
        for case in EVENTS:
            for key in ("name", "acl", "ads", "data", "writes", "read_only"):
                sim = SyntheticHandoff()

                def damage(stage, scenario, run):
                    if stage == "windows-verify":
                        if key == "writes":
                            sim.writes += 1
                        elif key == "read_only":
                            sim.read_only = not sim.read_only
                        else:
                            record = json.loads(sim.medium)
                            record[key] += "-damaged"
                            sim.medium = json.dumps(record, sort_keys=True).encode()
                    return sim.exchange(stage, scenario, run)

                self.assertFalse(run_case(GuestTransport(sim.preflight, damage), case, "trial"))
                self.assertEqual(sim.stages, list(STAGES))


if __name__ == "__main__":
    unittest.main()
