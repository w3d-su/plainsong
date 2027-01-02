"""CI runs the checks that used to be skipped or left to release time."""
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path
from textwrap import dedent

ROOT = Path(__file__).resolve().parents[3]
CI = (ROOT / ".github/workflows/ci.yml").read_text()
MAKEFILE = (ROOT / "Makefile").read_text()


def target_body(name):
    match = re.search(rf"^{re.escape(name)}:.*\n((?:\t.*\n)+)", MAKEFILE, re.M)
    return match.group(1) if match else ""


def condition_blocks_pull_request(condition):
    if not condition:
        return False
    condition = condition.strip()
    if condition.startswith("${{") and condition.endswith("}}"):
        condition = condition[3:-2].strip()
    condition = " ".join(condition.lower().split())
    return condition in {"false", "always() && false"} or bool(
        re.fullmatch(r"github\.event_name\s*(?:==\s*['\"]push['\"]|!=\s*['\"]pull_request['\"])", condition)
    )


def run_scripts(workflow):
    """Return shell bodies attached to YAML `run` keys.

    This intentionally stays dependency-free because the CI tooling tests run
    before any package installation. It is narrow enough for the workflow
    syntax used here and avoids treating comments or arbitrary YAML text as an
    executable step.
    """
    lines = workflow.splitlines()
    scripts = []
    job_condition = ""
    step_condition = ""
    for index, line in enumerate(lines):
        job = re.match(r"^  [A-Za-z0-9_-]+:\s*$", line)
        if job:
            job_condition = ""
            step_condition = ""
        job_if = re.match(r"^    if:\s*(.*)$", line)
        if job_if:
            job_condition = job_if.group(1)
        if re.match(r"^      -\s", line):
            step_condition = ""
        step_if = re.match(r"^        if:\s*(.*)$", line)
        if step_if:
            step_condition = step_if.group(1)
        match = re.match(r"^(?P<indent>\s*)run:\s*(?P<body>.*)$", line)
        if not match:
            continue
        if condition_blocks_pull_request(job_condition) or condition_blocks_pull_request(step_condition):
            continue
        indent = len(match.group("indent"))
        body = match.group("body")
        if body.startswith(("|", ">")):
            body_lines = []
            for following in lines[index + 1:]:
                if following.strip() and len(following) - len(following.lstrip()) <= indent:
                    break
                body_lines.append(following)
            body = "\n".join(body_lines)
        scripts.append(re.sub(r"(?m)^\s*#.*$", "", body))
    return scripts


class CICoverageTests(unittest.TestCase):
    def test_required_aggregate_includes_every_ci_job(self):
        jobs = re.search(r"(?ms)^jobs:\n(.*?)(?=^  build-and-test:)", CI)
        self.assertIsNotNone(jobs, "CI jobs must appear before the required aggregate")
        declared = set(re.findall(r"(?m)^  ([A-Za-z0-9_-]+):", jobs[1]))

        aggregate = re.search(r"(?m)^    needs: \[([^]]+)\]$", CI)
        self.assertIsNotNone(aggregate, "build-and-test must enumerate its upstream jobs")
        required = {name.strip() for name in aggregate[1].split(",")}

        self.assertEqual(required, declared)

    def test_codeql_runs_on_manual_dispatch_and_is_aggregated(self):
        codeql = re.search(r"(?ms)^  codeql:\n(.*?)(?=^  [A-Za-z0-9_-]+:|\Z)", CI)
        self.assertIsNotNone(codeql)
        self.assertIn("if: ${{ needs.changes.outputs.docs_only != 'true' }}", codeql[1])
        self.assertNotIn("github.event_name != 'workflow_dispatch'", codeql[1])
        self.assertIn("needs: [changes, codeql,", CI)

    def test_codeql_is_part_of_the_required_gate_and_runs_on_dispatch(self):
        aggregate = re.search(r"(?ms)^  build-and-test:\n.*?^    needs: \[([^]]+)\]", CI)
        self.assertIsNotNone(aggregate, "build-and-test must declare its complete needs list")
        self.assertIn("codeql", {name.strip() for name in aggregate[1].split(",")})
        codeql = re.search(r"(?ms)^  codeql:\n.*?^    if: \$\{\{ ([^\n]+) \}\}", CI)
        self.assertIsNotNone(codeql, "codeql must have an explicit condition")
        self.assertNotIn("github.event_name != 'workflow_dispatch'", codeql[1])

    def test_docs_classifier_keeps_shipped_files_and_test_inputs(self):
        step = re.search(
            r"^      - name: Classify changed paths\n(?:        [^\n]*\n|\n)*?"
            r"        run: \|\n((?:          [^\n]*\n|[ \t]*\n)+)", CI, re.M)
        self.assertIsNotNone(step, "Classify changed paths must have a shell script")
        script = dedent(step[1])
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)

            def git(*args):
                subprocess.run(["git", *args], cwd=directory, check=True, capture_output=True)

            def commit(name):
                git("add", ".")
                git("-c", "user.name=CI", "-c", "user.email=ci@example.invalid", "commit", "-qm", name)

            def classify(event="pull_request", before=""):
                output = directory / ".git/output"
                output.write_text("")
                head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=directory, text=True).strip()
                env = dict(os.environ, GITHUB_EVENT_NAME=event, GITHUB_SHA=head, PUSH_BEFORE=before,
                           RUNNER_TEMP=".git", GITHUB_OUTPUT=str(output))
                subprocess.run(["bash", "-c", script], cwd=directory, check=True, capture_output=True, env=env)
                return output.read_text().strip()

            git("init", "-q")
            (directory / "Scripts/ci").mkdir(parents=True)
            (directory / "Scripts/ci/docs-only.py").write_bytes((ROOT / "Scripts/ci/docs-only.py").read_bytes())
            (directory / "README.md").write_text("first")
            (directory / "docs/guide").mkdir(parents=True)
            commit("base")
            (directory / "docs/guide/file with\nnewline.md").write_text("guide")
            (directory / "docs/guide/diagram.png").write_bytes(b"fixture")
            (directory / "README.md").write_text("second")
            commit("prose")
            self.assertEqual(classify(), "docs_only=true")
            self.assertEqual(classify("push", "HEAD^1"), "docs_only=true")
            self.assertEqual(classify("push", "0" * 40), "docs_only=false")
            self.assertEqual(classify("workflow_dispatch"), "docs_only=false")
            for name in ("LICENSE", "agent.md", "docs/perf-log.md", "docs/evidence/case.md",
                         "docs/ios/evidence/validation/required-hosted-smoke.txt", "docs/perf/data.tsv",
                         "docs/script.py", "App/File.swift"):
                path = directory / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(name)
                commit("input")
                self.assertEqual(classify(), "docs_only=false", name)
            git("mv", "App/File.swift", "docs/guide/moved.md")
            commit("rename")
            self.assertEqual(classify(), "docs_only=false")
            (directory / "README.md").write_text("third")
            commit("prose after code")
            self.assertEqual(classify("push", "HEAD^1"), "docs_only=true")
            self.assertEqual(classify("push", "HEAD~2"), "docs_only=false")

    def test_pull_request_ci_runs_tooling_and_bundle_checks(self):
        scripts = run_scripts(CI)
        for command in ("make test-ci-tooling", "make test-ios-tooling", "make check-preview-bundle",
                        "Scripts/make-appcast.sh --self-test", "python3 Scripts/ci/test-package-workspace-build.py",
                        "python3 Scripts/ci/change_contracts.py HEAD^1 HEAD"):
            self.assertTrue(any(command in script for script in scripts), command)

    def test_ci_coverage_ignores_comments_outside_run_blocks(self):
        workflow = """
        # run: make test-ci-tooling
        jobs:
          lint:
            steps:
              - name: Real command
                run: |
                  make test-ios-tooling
        """
        scripts = run_scripts(dedent(workflow))
        self.assertNotIn("make test-ci-tooling", "\n".join(scripts))
        self.assertIn("make test-ios-tooling", "\n".join(scripts))

    def test_ci_coverage_ignores_jobs_that_do_not_run_on_pull_requests(self):
        workflow = """
        jobs:
          disabled:
            if: ${{ false }}
            steps:
              - name: Disabled command
                run: make test-ci-tooling
          push:
            if: ${{ github.event_name == 'push' }}
            steps:
              - name: Push-only command
                run: make test-ios-tooling
          live:
            steps:
              - if: ${{ github.event_name == 'pull_request' }}
                run: make check-preview-bundle
        """
        scripts = "\n".join(run_scripts(dedent(workflow)))
        self.assertNotIn("make test-ci-tooling", scripts)
        self.assertNotIn("make test-ios-tooling", scripts)
        self.assertIn("make check-preview-bundle", scripts)

    def test_unknown_test_package_lane_fails_closed(self):
        result = subprocess.run(
            ["make", "--no-print-directory", "test-packages-lane-does-not-exist"],
            cwd=ROOT,
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown test package lane", result.stderr)

    def test_hosted_runs_start_the_export_request_recorder(self):
        script = (ROOT / "Scripts/run-hosted-tests.sh").read_text()
        self.assertIn("export_html_network_proxy.py", script)
        self.assertIn("export TEST_RUNNER_PLAINSONG_EXPORT_TEST_PROXY_PORT", script)

    def test_preview_bundle_check_uses_a_temporary_output_and_fails_on_difference(self):
        self.assertRegex(MAKEFILE, r"(?m)^check-preview-bundle:\s*$")
        body = target_body("check-preview-bundle")
        build_script = (ROOT / "preview-src/build.mjs").read_text()
        self.assertIn("mktemp -d", body)
        self.assertIn("PREVIEW_BUNDLE_OUTPUT_DIR=", body)
        self.assertIn("diff -ru App/Resources/preview", body)
        self.assertIn("trap 'rm -rf", body)
        self.assertIn("status=$$?", body)
        self.assertIn('exit "$$status"', body)
        self.assertNotIn("git status", body)
        self.assertIn("process.env.PREVIEW_BUNDLE_OUTPUT_DIR", build_script)
        self.assertIn('|| "../App/Resources/preview"', build_script)
        self.assertIn("cd preview-src && npm run build", target_body("preview-bundle"))
        self.assertNotIn("PREVIEW_BUNDLE_OUTPUT_DIR", target_body("preview-bundle"))

    def test_every_phony_target_has_a_rule(self):
        phony = {name for line in re.findall(r"(?m)^\.PHONY:(.*)$", MAKEFILE) for name in line.split()}
        rules = set(re.findall(r"(?m)^([A-Za-z0-9_.-]+):", MAKEFILE))
        self.assertEqual(phony - rules, set())

    def test_unknown_package_lane_fails_closed(self):
        result = subprocess.run(
            ["make", "--no-print-directory", "test-packages-lane-does-not-exist"],
            cwd=ROOT,
            text=True,
            capture_output=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown test package lane", result.stderr)

    def test_clean_removes_every_package_and_the_release_directory(self):
        body = target_body("clean")
        for path in ("Plainsong.xcodeproj", "build", "Packages/*/.build", "Packages/*/build"):
            self.assertIn(path, body.split())

    def assert_ignored(self, *paths):
        for path in paths:
            ignored = subprocess.run(["git", "check-ignore", "-q", path], cwd=ROOT)
            self.assertEqual(ignored.returncode, 0, path)

    def test_python_caches_are_ignored(self):
        self.assert_ignored("Scripts/ios/__pycache__/x.cpython-312.pyc", "Scripts/ci/tests/__pycache__/")

    # Claude Code loads CLAUDE.local.md from subdirectories too, so the rule must
    # match at any depth, not only at the root.
    def test_local_agent_instructions_are_ignored_at_any_depth(self):
        self.assert_ignored("CLAUDE.local.md", "Packages/EditorKit/CLAUDE.local.md")


if __name__ == "__main__":
    unittest.main()
