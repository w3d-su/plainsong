import contextlib
import http.client
import io
import json
from pathlib import Path
import plistlib
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
from urllib.parse import urlsplit


ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "Scripts/update-validation"))
from observations import FeedServer, HeldRequest, observation, order, recovery_evidence, summary, uptime
import run as runner


PATH = "/test/appcast.xml"
REQUEST = {"path": PATH, "agent": "Plainsong/1 Sparkle/2.10.0", "pid": "11", "start": 10, "end": 40}
DIGEST = "30c0a71ef955fbc9dc7f5b68300881d6a27774ae8e9a1d5e95b1bcda17ca4eb6"
IDENTITY = f"id=6738AB19-256D-46A7-AC14-244AA2BB4037 revision=1 bytes=38 sha256={DIGEST}"
PREPARE = f"U-G5 refused pid=11 {IDENTITY}\nU-G5 accepted pid=11 {IDENTITY}\n"
RELAUNCH = f"U-G5 restored pid=12 {IDENTITY}\n"


def sample(arm="B", workload="typing", values=None, start=20, end=30):
    if values is None:
        values = "1,2,3,6,4,5" if workload == "typing" else "156.1,440.3,2"
    return f"U-G8 {arm} {workload} pid=11 start={start} end={end} values={values}\n"


def plan_fixture(target, identifier):
    return plistlib.dumps({target: {"TestHostBundleIdentifier": identifier,
                                    "TestHostPath": "__TESTROOT__/Release/Plainsong.app",
                                    "TestBundlePath": f"__TESTHOST__/Contents/PlugIns/{target}.xctest"}})


def get_feed(address):
    client = http.client.HTTPConnection(*address, timeout=2)
    client.request("GET", PATH + "?cachebust=123", headers={"User-Agent": REQUEST["agent"], "X-Plainsong-Host": "11"})
    return client


def wait_for(predicate):
    deadline = time.monotonic() + 2
    while not predicate():
        if time.monotonic() > deadline:
            raise AssertionError("loopback request was not observed")
        time.sleep(0.002)


class UpdateValidationTests(unittest.TestCase):
    def test_fresh_run_keeps_the_same_port_through_build_smoke_and_measurement(self):
        def check_build(work, arm, run, feed, recovery, **options):
            address = ("127.0.0.1", urlsplit(feed).port)
            with socket.socket() as competitor, self.assertRaises(OSError):
                competitor.bind(address)
            return arm

        with tempfile.TemporaryDirectory() as directory, contextlib.ExitStack() as stack:
            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            stack.enter_context(patch.object(runner, "ROOT", Path(directory)))
            stack.enter_context(patch.object(sys, "argv", ["run.py", "performance", "--pairs", "1"]))
            stack.enter_context(patch.object(runner, "git", return_value="fixture"))
            project = stack.enter_context(patch.object(runner, "project"))
            build = stack.enter_context(patch.object(runner, "build", side_effect=check_build))
            smoke = stack.enter_context(patch.object(runner, "smoke"))
            measure = stack.enter_context(patch.object(runner, "measure"))
            runner.main()
            self.assertEqual(build.call_count, 2)
            server = smoke.call_args.args[3]
            self.assertIs(server, measure.call_args.args[3])
            self.assertEqual(server.server_address[1], urlsplit(project.call_args.args[2]).port)
            self.assertEqual(server.fileno(), -1)

    def test_runner_rejects_an_owner_host_public_url_or_wrong_arm_before_launch(self):
        feed = "http://localhost:1234/test/appcast.xml"
        info = {"SUFeedURL": feed, "SUEnableAutomaticChecks": True, "SUAutomaticallyUpdate": False,
                "SURequireSignedFeed": True, "SUVerifyUpdateBeforeExtraction": True,
                "NSAppTransportSecurity": {"NSAllowsLocalNetworking": True},
                "CFBundleIdentifier": "app.plainsong.editor.updategate-test", "PLAINSONG_UPDATES_ENABLED": "YES"}
        with tempfile.TemporaryDirectory() as directory, patch.object(subprocess, "run") as command:
            work = Path(directory)
            products = work / "derived/Build/Products"
            plist = products / "Release/Plainsong.app/Contents/Info.plist"
            plist.parent.mkdir(parents=True)
            plan = products / "PerformanceTests.xctestrun"
            plan.write_bytes(plan_fixture("PerformanceTests", info["CFBundleIdentifier"]))
            for wrong in ("https://w3d-su.github.io/plainsong/appcast.xml", "http://localhost/test/appcast.xml",
                          "http://localhost:1234/other/appcast.xml", "http://localhost.invalid:1234/test/appcast.xml"):
                with self.subTest(feed=wrong), self.assertRaises(ValueError):
                    runner.validate_feed({**info, "SUFeedURL": wrong}, wrong, "test")
            for key, value in (("CFBundleIdentifier", "app.plainsong.editor"), ("SUAutomaticallyUpdate", True),
                               ("PLAINSONG_UPDATES_ENABLED", "NO"), ("SURequireSignedFeed", False),
                               ("SUFeedURL", "https://w3d-su.github.io/plainsong/appcast.xml")):
                plist.write_bytes(plistlib.dumps({**info, key: value}))
                with self.subTest(key=key), self.assertRaises(ValueError):
                    runner.build(work, "B", "test", feed, False)
            plist.write_bytes(plistlib.dumps(info))
            plan.write_bytes(plan_fixture("PerformanceTests", "app.plainsong.editor"))
            with self.assertRaisesRegex(ValueError, "unexpected test host"):
                runner.build(work, "B", "test", feed, False)
            plan.write_bytes(plan_fixture("PerformanceTests", info["CFBundleIdentifier"]))
            self.assertEqual(runner.build(work, "B", "test", feed, False), plan)
            build = command.call_args.args[0]
            self.assertIn("Release", build)
            self.assertIn("ONLY_ACTIVE_ARCH=YES", build)
            self.assertIn("PLAINSONG_UPDATES_ENABLED=YES", build)
            self.assertIn("-onlyUsePackageVersionsFromResolvedFile", build)
            self.assertIn("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) PLAINSONG_UPDATE_VALIDATION", build)
            self.assertEqual(build[build.index("-jobs") + 1], "2")
            recovery = products / "Plainsong.xctestrun"
            recovery.write_bytes(plan_fixture("PlainsongTests", info["CFBundleIdentifier"]))
            plist.write_bytes(plistlib.dumps({**info, "PLAINSONG_UPDATES_ENABLED": "NO"}))
            self.assertEqual(runner.build(work, "A", "test", feed, True), recovery)
            build = command.call_args.args[0]
            self.assertIn("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG", build)
            self.assertIn("-only-testing:PlainsongTests", build)
            self.assertIn("PLAINSONG_UPDATES_ENABLED=NO", build)
            self.assertEqual(runner.build(work, "A", "test", feed, False), plan)
            self.assertIn("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) PLAINSONG_UPDATE_VALIDATION",
                          command.call_args.args[0])

    def test_reuse_rechecks_both_hosts_and_writes_separate_evidence_without_building(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.ExitStack() as stack:
            root = Path(directory)
            original = root / "build/update-validation-test"
            original.mkdir(parents=True)
            identifier = "6738ab19-256d-46a7-ac14-244aa2bb4037"
            occupied = stack.enter_context(FeedServer(("127.0.0.1", 0), HeldRequest))
            port = occupied.server_port
            feed = f"http://localhost:{port}/{identifier}/appcast.xml"
            runner.save(original / "run.json", {"revision": "prior", "destination": runner.DESTINATION,
                                                "configuration": "Release", "feed": feed})
            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            stack.enter_context(patch.object(runner, "ROOT", root))
            stack.enter_context(patch.object(sys, "argv", ["run.py", "performance", "--pairs", "1",
                                                            "--reuse-products", str(original)]))
            build = stack.enter_context(patch.object(runner, "build"))
            validated = stack.enter_context(patch.object(runner, "validated_plan", side_effect=["off", "on"] * 3))
            smoke = stack.enter_context(patch.object(runner, "smoke"))
            measure = stack.enter_context(patch.object(runner, "measure"))
            with self.assertRaisesRegex(OSError, str(port)):
                runner.main()
            occupied.server_close()
            smoke.assert_not_called()
            measure.assert_not_called()
            self.assertFalse(list(original.glob("repeat-*")))
            runner.main()
            runner.main()
            self.assertEqual([call.args[2] for call in validated.call_args_list], list("ABABAB"))
            self.assertEqual(smoke.call_count, 2)
            server = smoke.call_args.args[3]
            self.assertEqual(server.server_address, ("127.0.0.1", port))
            self.assertEqual(measure.call_args.args[1:], ({"A": "off", "B": "on"}, identifier, server,
                                                         f"/{identifier}/appcast.xml", 1))
            reports = list(original.glob("repeat-*/run.json"))
            self.assertEqual(len(reports), 2)
            self.assertEqual(json.loads(reports[0].read_text())["revision"], "prior")
            with self.assertRaises(ValueError):
                runner.reuse_products(root)
            build.assert_not_called()

    def test_smoke_validates_live_request_without_accepting_measurements(self):
        for arm, requests in (("A", []), ("B", [REQUEST])):
            log = sample(arm, "smoke", "")
            self.assertEqual(observation(log, requests, arm, "smoke", PATH)["metrics"], {})
            with self.assertRaises(ValueError):
                observation(log, requests, arm, "typing", PATH)
            with self.assertRaises(ValueError):
                observation(log, [] if requests else [REQUEST], arm, "smoke", PATH)
            with self.assertRaises(ValueError):
                observation(sample(arm, "smoke", "1"), requests, arm, "smoke", PATH)

    def test_both_rebuilds_release_after_recovery_and_stops_on_failed_smoke(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.ExitStack() as stack:
            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            stack.enter_context(patch.object(runner, "ROOT", Path(directory)))
            stack.enter_context(patch.object(sys, "argv", ["run.py", "both", "--pairs", "1"]))
            stack.enter_context(patch.object(runner, "git", return_value="fixture"))
            stack.enter_context(patch.object(runner, "project"))
            build = stack.enter_context(patch.object(runner, "build", side_effect=["recovery", "off", "on"]))
            recovery = stack.enter_context(patch.object(runner, "recover"))
            smoke = stack.enter_context(patch.object(runner, "smoke", side_effect=ValueError("no request")))
            measure = stack.enter_context(patch.object(runner, "measure"))
            with self.assertRaisesRegex(ValueError, "no request"):
                runner.main()
            self.assertEqual([(call.args[1], call.args[4], call.kwargs.get("snapshot", False))
                              for call in build.call_args_list],
                             [("A", True, False), ("A", False, True), ("B", False, False)])
            self.assertEqual(recovery.call_args.args[1], "recovery")
            self.assertEqual(smoke.call_args.args[1], {"A": "off", "B": "on"})
            self.assertEqual(smoke.call_args.args[3].fileno(), -1)
            measure.assert_not_called()

    def test_refusal_retry_and_matching_fresh_process_are_required(self):
        result = recovery_evidence(PREPARE, RELAUNCH)
        self.assertEqual((result["revision"], result["source_bytes"]), (1, 38))
        self.assertEqual(result["source_sha256"], DIGEST)
        for invalid in ("", RELAUNCH * 2, RELAUNCH.replace("pid=12", "pid=11"),
                        RELAUNCH.replace("pid=12", "pid=0"), RELAUNCH + "U-G5 corrupted\n",
                        RELAUNCH.replace("6738", "6739"), RELAUNCH.replace("bytes=38", "bytes=39"),
                        RELAUNCH.replace(DIGEST, "0" * 64), RELAUNCH.replace(DIGEST, ""),
                        RELAUNCH.replace("revision=1", "revision=2")):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                recovery_evidence(PREPARE, invalid)
        for invalid in (PREPARE.splitlines()[1], PREPARE.replace("refused", "accepted"), PREPARE * 2):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                recovery_evidence(invalid, RELAUNCH)

    def test_check_rejects_an_idle_updater_or_requests_outside_the_typing_interval(self):
        for requests in ([], [REQUEST, REQUEST], [{**REQUEST, "path": "/archive.dmg"}],
                         [{**REQUEST, "agent": "curl"}], [{**REQUEST, "pid": "12"}],
                         [{**REQUEST, "start": 21}], [{**REQUEST, "end": 29}],
                         [{**REQUEST, "start": 20}], [{**REQUEST, "end": 30}]):
            with self.subTest(requests=requests), self.assertRaises(ValueError):
                observation(sample(), requests, "B", "typing", PATH)
        with self.assertRaises(ValueError):
            observation(sample("A"), [REQUEST], "A", "typing", PATH)

    def test_real_loopback_request_is_held_and_disconnect_is_observed(self):
        server = FeedServer(("127.0.0.1", 0), HeldRequest)
        self.addCleanup(server.server_close)
        with server.observe() as requests:
            client = get_feed(server.server_address)
            self.addCleanup(client.close)
            wait_for(lambda: len(requests) == 1)
            start = uptime()
            time.sleep(0.01)
            end = uptime()
            self.assertNotIn("end", requests[0])
            client.close()
            wait_for(lambda: "end" in requests[0])
            late = uptime()
        log = sample(start=start, end=end)
        self.assertEqual(observation(log, requests, "B", "typing", PATH)["metrics"]["marked_max_ms"], 6)
        with self.assertRaisesRegex(ValueError, "span"):
            observation(sample(start=start, end=late), requests, "B", "typing", PATH)

    def test_observation_drains_live_handlers_before_reusing_the_listener(self):
        with FeedServer(("127.0.0.1", 0), HeldRequest) as server:
            with server.observe() as first:
                client = get_feed(server.server_address)
                self.addCleanup(client.close)
                wait_for(lambda: len(first) == 1)
                self.assertNotIn("end", first[0])
            self.assertIn("end", first[0])
            with socket.socket() as competitor, self.assertRaises(OSError):
                competitor.bind(server.server_address)
            with server.observe() as second:
                self.assertEqual(second, [])
                self.assertFalse(server.finished.is_set())
                self.assertEqual(len(first), 1)

    def test_skips_missing_samples_and_nonfinite_values_fail(self):
        for invalid in ("", sample() * 2, sample("A"), sample("B", "memory"), sample(start=30),
                        sample(values="1,2,3,4,5"), sample(values="0,nan,1,2,3,4"),
                        sample(values="-1,2,3,4,5,6"), sample(values="1,2,3,4,5,inf")):
            with self.subTest(log=invalid), self.assertRaises(ValueError):
                observation(invalid, [REQUEST], "B", "typing", PATH)

    def test_host_and_helper_memory_are_separate_and_only_two_live_views_count(self):
        log = "M5 PERF memory 8 warm sessions + 1 webview RSS 123 MB\n"
        with self.assertRaises(ValueError):
            observation(log, [REQUEST], "B", "memory", PATH)
        result = observation(log + sample("B", "memory"), [REQUEST], "B", "memory", PATH)
        self.assertEqual(result["metrics"], {"host_rss_mib": 156.1, "helper_rss_mib": 440.3, "helper_count": 2})
        for invalid in ("0,4,2", "156", "156,2", "156,0,-1", "156,3,2.5", "156,inf,2"):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                observation(sample("B", "memory", invalid), [REQUEST], "B", "memory", PATH)

    def test_pairs_are_matched_by_round_and_arm(self):
        data = []
        for pair, delta in enumerate([2, 1, -9], 1):
            for arm in order(pair):
                for workload in ("typing", "memory"):
                    result = observation(sample(arm, workload), [REQUEST] if arm == "B" else [], arm, workload, PATH)
                    if workload == "memory":
                        result["metrics"]["host_rss_mib"] = pair * 100 + (delta if arm == "B" else 0)
                    data.append({**result, "pair": pair})
        memory = summary(data, 3)["host_rss_mib"]
        self.assertEqual(memory["paired_B_minus_A_median"], 1)
        self.assertEqual(memory["B_higher"], 2)
        for incomplete in (data[:-1], data * 2, [], list(reversed(data))):
            with self.assertRaises(ValueError):
                summary(incomplete, 3)

    def test_runner_writes_evidence_for_every_arm_excluding_warmups_from_summary(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()):
            work = Path(directory)
            def host(plan, prefix, workload, variables):
                values = "" if workload == "smoke" else None
                if plan == "A":
                    return sample(plan, workload, values)
                client = get_feed(server.server_address)
                self.addCleanup(client.close)
                wait_for(lambda: len(server.requests) == 1)
                start = uptime()
                time.sleep(0.005)
                end = uptime()
                client.close()
                return sample(plan, workload, values, start=start, end=end)

            with patch.object(runner, "hosted", side_effect=host), FeedServer(("127.0.0.1", 0), HeldRequest) as server:
                plans = {"A": "A", "B": "B"}
                runner.smoke(work, plans, "test", server, PATH)
                self.assertFalse((work / "summary.json").exists())
                runner.measure(work, plans, "test", server, PATH, 1)
            report = json.loads((work / "summary.json").read_text())
            self.assertEqual([row["pair"] for row in report["samples"]], [1] * 4)
            self.assertEqual(len(list(work.glob("*.requests.json"))), 10)
            self.assertEqual(report["failures"], [])

    def test_exceeded_limits_retain_samples_and_fail_after_both_workloads(self):
        requests = []

        def observe():
            requests.clear()
            return contextlib.nullcontext(requests)

        def host(plan, prefix, workload, variables):
            if plan == "B":
                requests.append(REQUEST)
            if prefix.name == "0-typing-A":
                prefix.with_suffix(".log").write_text(sample(plan, workload, "1,2,3,4,5,16"))
                raise subprocess.CalledProcessError(65, "xcodebuild")
            if prefix.name == "1-memory-B":
                return sample(plan, workload, "400,123,2")
            return sample(plan, workload)

        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()):
            work = Path(directory)
            with patch.object(runner, "hosted", side_effect=host), FeedServer(("127.0.0.1", 0), HeldRequest) as server:
                server.observe = observe
                with self.assertRaisesRegex(ValueError, "Performance budget exceeded"):
                    runner.measure(work, {"A": "A", "B": "B"}, "test", server, PATH, 1)
            report = json.loads((work / "summary.json").read_text())
            self.assertEqual(report["failures"], ["0-typing-A: marked_max_ms", "1-memory-B: host_rss_mib"])
            self.assertEqual(len(report["samples"]), 4)
            self.assertEqual(json.loads((work / "0-typing-A.json").read_text())["xcodebuild_exit"], 65)

    def test_other_xctest_failures_stop_immediately_even_with_a_valid_sample(self):
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()):
            work = Path(directory)
            (work / "1-typing-A.log").write_text(sample("A"))
            with FeedServer(("127.0.0.1", 0), HeldRequest) as server, \
                    patch.object(runner, "hosted", side_effect=subprocess.CalledProcessError(65, "xcodebuild")):
                with self.assertRaisesRegex(ValueError, "outside the performance budgets"):
                    runner.probe(work, "A", "test", server, PATH, 1, "typing", "A")
            self.assertEqual(json.loads((work / "1-typing-A.json").read_text())["xcodebuild_exit"], 65)

    def test_interruption_keeps_complete_pairs_and_does_not_claim_the_requested_total(self):
        def probe(work, plan, run, server, path, pair, workload, arm):
            if pair == 2:
                raise ValueError("interrupted")
            result = observation(sample(arm, workload), [REQUEST] if arm == "B" else [], arm, workload, path)
            return {**result, "pair": pair, "breaches": []}

        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()):
            work = Path(directory)
            with patch.object(runner, "probe", side_effect=probe), self.assertRaisesRegex(ValueError, "interrupted"):
                runner.measure(work, {"A": "A", "B": "B"}, "test", None, PATH, 20)
            report = json.loads((work / "summary.json").read_text())
            self.assertEqual((report["pairs"], report["requested_pairs"]), (1, 20))
            self.assertEqual(len(report["samples"]), 4)

    def test_hosted_runner_propagates_failures_and_selects_real_tests(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(subprocess, "run") as command:
            prefix = Path(directory) / "trial"
            command.side_effect = subprocess.CalledProcessError(65, "xcodebuild")
            for workload, selector in runner.TESTS.items():
                with self.assertRaises(subprocess.CalledProcessError):
                    runner.hosted("plan.xctestrun", prefix, workload, {"UPDATE_ARM": "A"})
                args = command.call_args.args[0]
                self.assertIn("-only-testing:" + selector, args)
                self.assertEqual(args[args.index("-jobs") + 1], "2")
                self.assertEqual(args[args.index("-collect-test-diagnostics") + 1], "never")
                self.assertTrue(command.call_args.kwargs["check"])
                self.assertEqual(command.call_args.kwargs["env"]["TEST_RUNNER_PLAINSONG_UPDATE_ARM"], "A")
                self.assertEqual(command.call_args.kwargs["env"]["TEST_RUNNER_CI"], "false")
                self.assertEqual(command.call_args.kwargs["env"]["TEST_RUNNER_GITHUB_ACTIONS"], "false")
