"""Compile and run native encoder probes under separate macOS sandbox profiles."""

from pathlib import Path
import shutil
import subprocess
import tempfile


SANDBOX = "/usr/bin/sandbox-exec"
SYSTEM = """
(version 1)
(deny default)
(import "dyld-support.sb")
(allow sysctl-read)
(allow file-read* file-map-executable
    (subpath "/System/Library") (subpath "/usr/lib")
    (subpath "/Library/Apple/System/Library") (literal "/dev/null"))
"""
BUILD = SYSTEM + """
(allow process-fork)
(allow process-exec file-read* file-map-executable (subpath (param "TOOLCHAIN")) (subpath "/usr/bin"))
(allow file-read* (subpath (param "INPUT")))
(allow file-read* file-write* file-map-executable (subpath (param "SCRATCH")))
(allow file-read-metadata)
"""
RUN = SYSTEM + """
(allow process-exec file-read* file-map-executable (literal (param "PROBE")))
"""


def compile_probe(staging, binary):
    compiler = Path(subprocess.check_output(["/usr/bin/xcrun", "--find", "swiftc"], text=True).strip())
    sdk = Path(subprocess.check_output(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip())
    developer = next(parent for parent in compiler.parents if parent.name in {"Developer", "CommandLineTools"})
    toolchain = developer.parent if developer.parent.name == "Contents" else developer
    with tempfile.TemporaryDirectory() as temporary:
        scratch = Path(temporary).resolve()
        product = scratch / "probe"
        command = [SANDBOX, "-D", f"TOOLCHAIN={toolchain}", "-D", f"INPUT={staging.resolve()}",
                   "-D", f"SCRATCH={scratch}", "-p", BUILD, compiler, "-sdk", sdk, "-O",
                   "-module-cache-path", scratch / "modules", "-module-name", "Probe",
                   "WorkspacePathByteKey.swift", "WorkspaceDisplayNodeID.swift", "main.swift", "-o", product]
        result = subprocess.run(command, cwd=staging, env={"PATH": f"{compiler.parent}:/usr/bin",
                                "TMPDIR": str(scratch), "HOME": str(scratch), "DEVELOPER_DIR": str(developer)},
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=180)
        if result.returncode == 0:
            if product.is_symlink() or not product.is_file():
                raise RuntimeError("compiler did not produce a regular executable")
            shutil.copy2(product, binary)
        return result


def limit_output():
    import resource

    resource.setrlimit(resource.RLIMIT_FSIZE, (65536, 65536))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))


def run_probe(binary, *arguments, timeout):
    executable = binary.resolve()
    command = [SANDBOX, "-D", f"PROBE={executable}", "-p", RUN, executable, *arguments]
    with tempfile.TemporaryFile() as output:
        subprocess.run(command, cwd="/", env={}, stdin=subprocess.DEVNULL, stdout=output,
                       stderr=subprocess.DEVNULL, check=True, timeout=timeout, preexec_fn=limit_output)
        output.seek(0)
        return output.read()
