"""Test hosted-test selection without Xcode, an SDK, or network access."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import textwrap
import unittest


ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "Scripts/run-hosted-tests.sh"


class HostedScriptFixture:
    def __init__(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.scripts = self.root / "Scripts"
        self.scripts.mkdir()
        shutil.copy2(SCRIPT, self.scripts / "run-hosted-tests.sh")
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.tmp = self.root / "tmp"
        self.tmp.mkdir()
        self.xcode_log = self.root / "xcodebuild.log"
        self.python_log = self.root / "python.log"
        self.xcode_log.write_text("")
        self.python_log.write_text("")
        self._write_fake_xcodebuild()
        self.python = self.bin / "python3"
        self._write_fake_python()
        self.bash = shutil.which("bash") or "/bin/bash"
        self.environment = os.environ.copy()
        self.environment.update(
            {
                "PATH": str(self.bin) + os.pathsep + os.environ.get("PATH", ""),
                "PLAINSONG_PYTHON3": str(self.python),
                "TMPDIR": str(self.tmp),
                "XCODE_LOG": str(self.xcode_log),
                "PYTHON_LOG": str(self.python_log),
                # The fixture's default represents a local run even when the
                # surrounding CI process exports its own marker variables.
                "CI": "false",
                "GITHUB_ACTIONS": "false",
                "TEST_RUNNER_CI": "false",
                "TEST_RUNNER_GITHUB_ACTIONS": "false",
            }
        )

    def _write_fake_xcodebuild(self):
        path = self.bin / "xcodebuild"
        path.write_text(
            "#!/bin/sh\n"
            'printf \'%s\\n\' "$*" >> "$XCODE_LOG"\n'
            'exit "${FAKE_XCODEBUILD_STATUS:-0}"\n'
        )
        path.chmod(0o755)

    def _write_fake_python(self):
        self.python.write_text(
            textwrap.dedent(
                """
                #!/bin/sh
                printf '%s\n' "$*" >> "$PYTHON_LOG"
                if [ "$1" = Scripts/export_html_network_proxy.py ]; then
                    printf '4242\n' > "$3"
                    exit 0
                fi
                if [ "$1" = Scripts/preflight-performance-resources.py ]; then
                    printf '{}\n' > "$3"
                    exit 0
                fi
                exit 0
                """
            ).lstrip()
        )
        self.python.chmod(0o755)

    def close(self):
        self.temporary.cleanup()

    def run(self, **variables):
        environment = self.environment.copy()
        environment.update({key: str(value) for key, value in variables.items()})
        return subprocess.run(
            [self.bash, str(self.scripts / "run-hosted-tests.sh")],
            cwd=self.root,
            env=environment,
            capture_output=True,
            text=True,
            timeout=15,
        )

    def xcode_calls(self):
        return self.xcode_log.read_text().splitlines()

    def python_calls(self):
        return self.python_log.read_text().splitlines()


class HostedSelectionTests(unittest.TestCase):
    def setUp(self):
        self.fixture = HostedScriptFixture()

    def tearDown(self):
        self.fixture.close()

    def test_bash_script_is_valid_without_running_xcode(self):
        result = subprocess.run(
            [self.fixture.bash, "-n", str(SCRIPT)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_focused_non_export_class_omits_recorder(self):
        result = self.fixture.run(
            XCODE_TEST_TARGETS="PlainsongTests/EditorFindHostedGateTests"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.fixture.python_calls(), [])
        self.assertIn(
            "-only-testing:PlainsongTests/EditorFindHostedGateTests test",
            self.fixture.xcode_calls()[0],
        )

    def test_focused_non_export_method_omits_recorder(self):
        result = self.fixture.run(
            XCODE_TEST_TARGETS=(
                "PlainsongTests/EditorFindHostedGateTests/"
                "testHostedFindBarOpens"
            )
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.fixture.python_calls(), [])

    def test_performance_and_ui_bundle_selections_omit_recorder(self):
        for target in ("PerformanceTests", "PlainsongUITests"):
            with self.subTest(target=target):
                self.fixture.python_log.write_text("")
                result = self.fixture.run(XCODE_TEST_TARGETS=target)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.fixture.python_calls(), [])

    def test_unknown_test_phase_fails_before_starting_tools(self):
        result = self.fixture.run(
            XCODE_TEST_PHASE="unexpected",
            XCODE_TEST_TARGETS="PlainsongTests/EditorFindHostedGateTests",
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("XCODE_TEST_PHASE", result.stderr)
        self.assertEqual(self.fixture.python_calls(), [])
        self.assertEqual(self.fixture.xcode_calls(), [])

    def test_unset_or_broad_selection_keeps_recorder(self):
        for variables in ({}, {"XCODE_TEST_TARGETS": "PlainsongTests"}):
            with self.subTest(variables=variables):
                self.fixture.python_log.write_text("")
                result = self.fixture.run(**variables)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(
                    any(
                        call.startswith("Scripts/export_html_network_proxy.py")
                        for call in self.fixture.python_calls()
                    )
                )

    def test_recorder_dependent_classes_keep_recorder(self):
        for target in (
            "PlainsongTests/ExportHTMLOfflineTests",
            "PlainsongTests/ExportHTMLOfflineTests/testOfflineReopen",
            "PlainsongTests/ExportPDFOfflineTests",
        ):
            with self.subTest(target=target):
                self.fixture.python_log.write_text("")
                result = self.fixture.run(XCODE_TEST_TARGETS=target)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(
                    any(
                        call.startswith("Scripts/export_html_network_proxy.py")
                        for call in self.fixture.python_calls()
                    )
                )

    def test_ci_keeps_recorder_even_for_a_focused_class(self):
        result = self.fixture.run(
            CI="true",
            XCODE_TEST_TARGETS="PlainsongTests/EditorFindHostedGateTests",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(
            any(
                call.startswith("Scripts/export_html_network_proxy.py")
                for call in self.fixture.python_calls()
            )
        )

    def test_unknown_selection_keeps_recorder(self):
        for target in ("PlainsongTests/", "   ", "PlainsongTests/Foo/Bar/Baz"):
            with self.subTest(target=target):
                self.fixture.python_log.write_text("")
                result = self.fixture.run(XCODE_TEST_TARGETS=target)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(
                    any(
                        call.startswith("Scripts/export_html_network_proxy.py")
                        for call in self.fixture.python_calls()
                    )
                )

    def test_skip_only_does_not_prove_that_full_run_is_safe(self):
        result = self.fixture.run(
            XCODE_SKIP_TESTS="PlainsongTests/ExportHTMLOfflineTests"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(
            any(
                call.startswith("Scripts/export_html_network_proxy.py")
                for call in self.fixture.python_calls()
            )
        )

    def test_external_recorder_port_is_preserved(self):
        result = self.fixture.run(
            TEST_RUNNER_PLAINSONG_EXPORT_TEST_PROXY_PORT="32123",
            XCODE_TEST_TARGETS="PlainsongTests",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.fixture.python_calls(), [])

    def test_build_phase_never_starts_recorder(self):
        derived = self.fixture.root / "derived"
        artifacts = self.fixture.root / "artifacts"
        result = self.fixture.run(
            XCODE_TEST_PHASE="build",
            XCODE_DERIVED_DATA=derived,
            XCODE_ARTIFACT_DIR=artifacts,
            XCODE_TEST_TARGETS="PlainsongTests",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.fixture.python_calls(), [])
        self.assertIn("build-for-testing", self.fixture.xcode_calls()[0])

    def test_performance_bundle_class_and_method_run_preflight(self):
        for target in (
            "PerformanceTests",
            "PerformanceTests/AppBackedEditorPerformanceTests",
            "PerformanceTests/AppBackedEditorPerformanceTests/"
            "testHostedGlassThemeTypingStaysUnderFrameBudget",
        ):
            with self.subTest(target=target):
                derived = self.fixture.root / target.replace("/", "-") / "derived"
                products = derived / "Build/Products"
                products.mkdir(parents=True)
                (products / "Plainsong.xctestrun").write_text("fixture")
                artifacts = derived.parent / "artifacts"
                artifacts.mkdir()
                self.fixture.python_log.write_text("")
                result = self.fixture.run(
                    XCODE_TEST_PHASE="test",
                    XCODE_DERIVED_DATA=derived,
                    XCODE_ARTIFACT_DIR=artifacts,
                    XCODE_TEST_TARGETS=target,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(
                    any(
                        call.startswith(
                            "Scripts/preflight-performance-resources.py"
                        )
                        for call in self.fixture.python_calls()
                    )
                )

    def test_missing_xcodebuild_fails_without_requiring_macos(self):
        empty_path = self.fixture.root / "empty-path"
        empty_path.mkdir()
        result = self.fixture.run(
            PATH=empty_path,
            XCODE_TEST_TARGETS="PlainsongTests/EditorFindHostedGateTests",
        )
        self.assertEqual(result.returncode, 127)
        self.assertIn("xcodebuild", result.stderr)

    def test_missing_python_fails_before_starting_recorder(self):
        missing = self.fixture.root / "missing-python3"
        result = self.fixture.run(
            PLAINSONG_PYTHON3=missing,
            XCODE_TEST_TARGETS="PlainsongTests",
        )
        self.assertEqual(result.returncode, 127)
        self.assertIn("Python 3", result.stderr)
        self.assertEqual(self.fixture.xcode_calls(), [])


if __name__ == "__main__":
    unittest.main()
