import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from textwrap import dedent


SCRIPTS = Path(__file__).resolve().parents[1]


class PackageWorkspaceBuildTests(unittest.TestCase):
    def check_target(self, kind, name, filename, product="PublicKit"):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            runner = root / "Scripts/ci/package-workspace.py"
            runner.parent.mkdir(parents=True)
            shutil.copyfile(SCRIPTS / "ci/package-workspace.py", runner)
            shutil.copyfile(SCRIPTS / "check-xctestrun-bundles.py", root / "Scripts/check-xctestrun-bundles.py")
            package = root / "Packages/Fixture"
            source = package / "Sources" / name / filename
            source.parent.mkdir(parents=True)
            (package / "Package.swift").write_text(dedent(f"""\
                // swift-tools-version: 6.0
                import PackageDescription
                let package = Package(
                    name: "Fixture",
                    products: [.library(name: "{product}", targets: ["PublicKit"])],
                    targets: [
                        .target(name: "PublicKit"),
                        .{kind}(name: "{name}"),
                        .testTarget(name: "PublicKitTests", dependencies: ["PublicKit"])
                    ]
                )
                """))
            public = package / "Sources/PublicKit"
            public.mkdir()
            (public / "PublicKit.swift").write_text("public let answer = 42\n")
            tests = package / "Tests/PublicKitTests"
            tests.mkdir(parents=True)
            (tests / "PublicKitTests.swift").write_text(dedent("""\
                import PublicKit
                import XCTest
                final class PublicKitTests: XCTestCase {
                    func testAnswer() { XCTAssertEqual(answer, 42) }
                }
                """))
            shared = [sys.executable, runner, "build", "Fixture"]
            standalone = ["swift", "build", "--package-path", package, "--build-tests"]
            env = {**os.environ, "PACKAGE_TEST_OUTPUT": str(root / "output")}
            diagnostic = f"{name} must compile"
            source.write_text(f'#error("{diagnostic}")\n')
            for command in (standalone, shared):
                result = subprocess.run(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                self.assertNotEqual(result.returncode, 0, f"{command[0]} accepted the broken {name}")
                self.assertRegex(result.stdout, rf"(?m)^.*\berror: [^\n]*{diagnostic}\b")
            source.write_text("let answer = 42\n")
            # xcodebuild stops at the first error and cancels the tasks still running, so the
            # failed build can leave PublicKit half built. Xcode 16 then fails the next build in
            # that DerivedData ("unable to open dependencies file"). CI's build starts empty.
            env["PACKAGE_TEST_OUTPUT"] = str(root / "passing")
            result = subprocess.run(shared, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            self.assertEqual(result.returncode, 0, result.stdout)

    def test_internal_target_without_consumers(self):
        self.check_target("target", "InternalKit", "InternalKit.swift")

    def test_implicit_executable_product(self):
        self.check_target("executableTarget", "FixtureTool", "main.swift")

    def test_unrelated_product_shares_internal_target_name(self):
        self.check_target("target", "InternalKit", "InternalKit.swift", product="InternalKit")


if __name__ == "__main__":
    unittest.main()
