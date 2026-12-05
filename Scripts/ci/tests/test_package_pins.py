"""The generated project builds only the committed package revisions (review High #47)."""
import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path
from textwrap import dedent

REPOSITORY = Path(__file__).resolve().parents[3]
RESOLVED = REPOSITORY / "Package.resolved"
INSTALLED = Path("Plainsong.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
CACHE = "Plainsong.xcodeproj/.xcodegen-cache"
CACHED_GENERATE = ["generate", "--use-cache", "--cache-path", CACHE]
FLAG = "-onlyUsePackageVersionsFromResolvedFile"
URL = re.compile(r"https://github\.com/[\w.-]+/[\w.-]+")


def identity(url):
    name = url.rstrip("/").rsplit("/", 1)[1].lower()
    return name[:-4] if name.endswith(".git") else name


def pins(path):
    return {pin["identity"]: pin["state"] for pin in json.loads(Path(path).read_text())["pins"]}


class PackagePinTests(unittest.TestCase):
    def testEveryPinNamesARevision(self):
        root = pins(RESOLVED)
        self.assertTrue(root)
        for name, state in root.items():
            self.assertRegex(state.get("revision", ""), r"^[0-9a-f]{40}$", name)

    def testEveryRemotePackageTheProjectNamesIsPinned(self):
        root = pins(RESOLVED)
        manifests = [REPOSITORY / "project.yml", *sorted((REPOSITORY / "Packages").glob("*/Package.swift"))]
        named = set()
        for manifest in manifests:
            for line in manifest.read_text().splitlines():
                if re.search(r"\burl:", line):
                    named.update(identity(url) for url in URL.findall(line))
        self.assertIn("yams", named)
        self.assertIn("sparkle", named)
        self.assertEqual(sorted(named - set(root)), [])

    def testThePackagePinsAgreeWithTheProjectPins(self):
        root = pins(RESOLVED)
        for path in sorted((REPOSITORY / "Packages").glob("*/Package.resolved")):
            for name, state in pins(path).items():
                self.assertEqual(state["revision"], root.get(name, {}).get("revision"),
                                 f"{path.relative_to(REPOSITORY)}: {name}")

    def testSparkleStaysAtTheRevisionProjectYmlNames(self):
        revision = re.search(r"Sparkle:\n(?:.*\n){1,4}?\s+revision: ([0-9a-f]{40})",
                             (REPOSITORY / "project.yml").read_text()).group(1)
        self.assertEqual(pins(RESOLVED)["sparkle"]["revision"], revision)

    def testNothingGeneratesTheProjectWithoutThePins(self):
        callers = ["Makefile", "Scripts/release.sh", "Scripts/ios/run-ios-archive.sh",
                   "Scripts/ios/run-ios-build.sh", "Scripts/ios/run-ios-tests.sh"]
        for caller in callers:
            text = (REPOSITORY / caller).read_text()
            self.assertIn("Scripts/generate-project.sh", text, caller)
            self.assertNotRegex(text, r"(?m)^\s*xcodegen generate\b", caller)

    def testShippedAndHostedBuildsRefuseToResolve(self):
        for caller in ("Scripts/release.sh", "Scripts/ios/run-ios-archive.sh", "Scripts/run-hosted-tests.sh"):
            self.assertIn(FLAG, (REPOSITORY / caller).read_text(), caller)


class ProjectGenerationTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        tools = root / "tools"
        tools.mkdir()
        fixture = root / "outputs"
        self.outputs = [
            "App/Info.plist", "App/Plainsong.entitlements", "AppIOS/Info.plist",
            "Plainsong.xcodeproj/project.pbxproj", "Plainsong.xcodeproj/project.xcworkspace/contents.xcworkspacedata",
            *(f"Plainsong.xcodeproj/xcshareddata/xcschemes/{scheme}.xcscheme" for scheme in
              ("Plainsong", "PerformanceTests", "PlainsongIOS", "IOSPreview", "IOSAcceptance")),
        ]
        for name in self.outputs:
            path = fixture / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        stub = tools / "xcodegen"
        stub.write_text(dedent("""\
            #!/bin/sh
            set -eu
            printf '%s\\n' "$@"
            case "$*" in
                'generate --only-plists') cp -R "$OUTPUT_FIXTURE/App" "$OUTPUT_FIXTURE/AppIOS" .; exit 0 ;;
                'generate --use-cache --cache-path '*)
                    if [ -f "$4" ]; then echo 'cache hit'; exit 0; fi ;;
                generate) ;;
                *) exit 2 ;;
            esac
            cp -R "$OUTPUT_FIXTURE/." .
            if [ "$#" -eq 4 ]; then echo cached > "$4"; fi
            """))
        builder = tools / "xcodebuild"
        builder.write_text("#!/bin/sh\nprintf '%s\\n' \"$*\"\n")
        for tool in (stub, builder):
            tool.chmod(0o755)
        self.project = root / "project"
        scripts = self.project / "Scripts"
        scripts.mkdir(parents=True)
        self.generator = scripts / "generate-project.sh"
        self.generator.symlink_to(REPOSITORY / "Scripts/generate-project.sh")
        self.lockfile = self.project / "Package.resolved"
        self.lockfile.write_bytes(RESOLVED.read_bytes())
        self.environment = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}", OUTPUT_FIXTURE=str(fixture),
                                PLAINSONG_INCREMENTAL_PROJECT="")

    def generate(self, incremental=False):
        return subprocess.run([str(self.generator)], cwd=self.project, capture_output=True, text=True,
                              env=dict(self.environment, PLAINSONG_INCREMENTAL_PROJECT="1" if incremental else ""))

    def testGenerateInstallsThePinsIntoTheProject(self):
        result = self.generate()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.project / INSTALLED).read_bytes(), RESOLVED.read_bytes())

    def testGenerateRefusesARepositoryWithoutPins(self):
        self.lockfile.unlink()
        result = self.generate()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.project / "Plainsong.xcodeproj").exists())

    def testIncrementalGenerationOnlyReusesTheCacheWithAllGeneratedOutputs(self):
        def generate():
            result = self.generate(incremental=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            return result.stdout.splitlines()

        self.assertEqual(generate(), ["generate", "--only-plists", *CACHED_GENERATE])
        self.assertEqual(generate(), [*CACHED_GENERATE, "cache hit"])
        for name in self.outputs:
            output = self.project / name
            for damage in ("missing", "empty"):
                with self.subTest(output=name, damage=damage):
                    if damage == "missing":
                        output.unlink()
                    else:
                        output.write_bytes(b"")
                    generate()
                    self.assertEqual(output.read_text(), name)
                    self.assertEqual(generate(), [*CACHED_GENERATE, "cache hit"])
        result = self.generate()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ["generate"])
        self.assertFalse((self.project / CACHE).exists())

    def testIncrementalGenerationWritesPinsOnlyWhenMissingOrChanged(self):
        installed = self.project / INSTALLED
        self.assertEqual(self.generate(incremental=True).returncode, 0)
        os.utime(installed, (1, 1))
        self.assertEqual(self.generate(incremental=True).returncode, 0)
        self.assertEqual(installed.stat().st_mtime_ns, 1_000_000_000)
        self.lockfile.write_bytes(self.lockfile.read_bytes() + b"\n")
        self.assertEqual(self.generate(incremental=True).returncode, 0)
        self.assertEqual(installed.read_bytes(), self.lockfile.read_bytes())
        installed.unlink()
        self.assertEqual(self.generate(incremental=True).returncode, 0)
        self.assertEqual(installed.read_bytes(), self.lockfile.read_bytes())

    def testMakeBuildUsesIncrementalGenerationAndRequiresTheCommittedPins(self):
        result = subprocess.run(["make", "-s", "-f", str(REPOSITORY / "Makefile"), "build"], cwd=self.project,
                                env=self.environment, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        *generator, build = result.stdout.splitlines()
        self.assertEqual(generator, ["generate", "--only-plists", *CACHED_GENERATE])
        self.assertIn(FLAG, build.split())


if __name__ == "__main__":
    unittest.main()
