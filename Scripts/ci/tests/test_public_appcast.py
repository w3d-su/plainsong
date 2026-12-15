import contextlib
import http.client
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "Scripts/ci"))
import check_public_appcast as appcast


FEED = b"<rss><channel><item><enclosure/></item></channel></rss>\n"


class PublicAppcastTests(unittest.TestCase):
    def setUp(self):
        self.enter(contextlib.redirect_stdout(io.StringIO()))
        self.sleep = self.enter(patch.object(appcast.time, "sleep"))
        self.connection = self.enter(patch.object(http.client, "HTTPSConnection"))
        self.response = self.connection.return_value.getresponse.return_value
        self.response.status = 200
        self.response.length = 0
        self.response.read.return_value = FEED

    def enter(self, manager):
        self.addCleanup(manager.__exit__, None, None, None)
        return manager.__enter__()

    def test_standalone_checks_remote_branch_against_shipped_url(self):
        self.assertIn(f'SUFeedURL: "{appcast.PUBLIC}"', (ROOT / "project.yml").read_text())
        with patch.object(sys, "argv", ["check_public_appcast.py"]):
            appcast.main()
        self.assertEqual([call.args[0] for call in self.connection.call_args_list],
                         ["raw.githubusercontent.com", "w3d-su.github.io"])
        self.assertEqual([call.args for call in self.connection.return_value.request.call_args_list],
                         [("GET", "/w3d-su/plainsong/gh-pages/appcast.xml"), ("GET", "/plainsong/appcast.xml")])
        self.sleep.assert_not_called()

    def test_redirects_missing_pages_and_server_errors_fail_even_for_matching_bytes(self):
        for status in (206, 301, 302, 404, 500):
            self.response.status = status
            with self.subTest(status=status), self.assertRaisesRegex(ValueError, f"HTTP {status}"):
                appcast.check(FEED, 1)
        self.response.read.assert_not_called()

    def test_deploy_check_uses_exact_git_blob_and_fails_if_pages_never_catches_up(self):
        with tempfile.TemporaryDirectory() as directory:
            blob = Path(directory) / "published.xml"
            blob.write_bytes(FEED + b"\n")
            arguments = ["check_public_appcast.py", "--published", str(blob), "--attempts", "3"]
            with patch.object(sys, "argv", arguments), self.assertRaisesRegex(SystemExit, "different bytes"):
                appcast.main()
            self.assertEqual(self.sleep.call_count, 2)
            self.assertEqual([call.args[0] for call in self.connection.call_args_list], ["w3d-su.github.io"] * 3)
            self.response.read.return_value = blob.read_bytes()
            with patch.object(sys, "argv", arguments):
                appcast.main()

    def test_retries_stale_or_failed_deploy_and_requires_identical_bytes(self):
        self.response.read.side_effect = [TimeoutError(), http.client.IncompleteRead(b"x"),
                                          FEED.rstrip(), FEED]
        appcast.check(FEED, 4)
        self.assertEqual(self.sleep.call_count, 3)
        self.assertEqual(self.connection.return_value.close.call_count, 4)

    def test_persistent_mismatch_truncation_or_empty_body_fails(self):
        for data, length in ((FEED + b"\n", 0), (FEED.replace(b"\n", b"\r\n"), 0),
                             (b"", 0), (FEED, 1), (b"<html>missing</html>", None)):
            self.response.read.return_value = data
            self.response.length = length
            with self.subTest(data=data), self.assertRaises(ValueError):
                appcast.check(FEED, 2)
        self.assertEqual(self.sleep.call_count, 5)

    def test_invalid_branch_or_retry_count_cannot_pass(self):
        for data in (b"<html/>", FEED.replace(b"rss", b"html"), b"<rss><channel/></rss>"):
            with self.subTest(data=data), self.assertRaises(ValueError):
                appcast.check(data, 1)
        with patch.object(appcast, "LIMIT", len(FEED) - 1), self.assertRaisesRegex(ValueError, "oversized"):
            appcast.check(FEED, 1)
        with patch.object(sys, "argv", ["check_public_appcast.py", "--attempts", "0"]), \
                contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            appcast.main()
        self.connection.assert_not_called()

    def test_already_pushed_feed_still_runs_separate_check_on_published_blob(self):
        workflow = (ROOT / ".github/workflows/publish-appcast.yml").read_text()
        check = workflow.split('push --quiet origin gh-pages', 1)[1]
        self.assertIn("\n      - name: Verify the public appcast", check)
        self.assertIn("git -C pages show HEAD:appcast.xml > published.xml", check)
        self.assertIn("cmp new/appcast.xml published.xml", check)
        self.assertIn("check_public_appcast.py --published published.xml --attempts", check)
