"""Pack immutable evidence bytes with portable, deterministic archive metadata."""

from contextlib import contextmanager
import gzip
import hashlib
import io
import json
from pathlib import Path
import tarfile
import tempfile


@contextmanager
def compressed(path):
    with tempfile.TemporaryDirectory(dir=path.parent) as temporary:
        staged = Path(temporary) / path.name
        with staged.open("wb") as raw, gzip.GzipFile(filename="", fileobj=raw, mode="wb", mtime=0) as stream:
            yield stream
        staged.replace(path)


def bundle(path, files):
    hashes = {}
    with compressed(path) as stream, tarfile.open(fileobj=stream, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for name, file in sorted(files.items()):
            data = file.read_bytes()
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mode = 0o755 if name.endswith("/probe") else 0o644
            archive.addfile(info, io.BytesIO(data))
            hashes[name] = hashlib.sha256(data).hexdigest()
    return hashes


def trial_files(out, release=False):
    files = {name: out / name for name in ("allocation.json", "registration.json")}
    jobs = json.loads(files["allocation.json"].read_bytes())
    if release:
        names = ["release-wire.json", "release-audit.json", "release-artifact.json"]
        files["release-registration.json"] = out / "release-registration.json"
    else:
        names = ["wire.json", "audit.json", "worker.json", "probes.json", "packet.json", "judge.json"]
        files["driver-as-tested.swift"] = out / "baseline/build-input/main.swift"
        files["baseline/probe"] = out / "baseline/probe"
    for job in jobs:
        folder = out / job["id"]
        optional = ["release-judge.json"] if release else ["judge-wire.json", "probe", "compiler.log"]
        for name in names + [item for item in optional if (folder / item).is_file()]:
            files[f"{job['id']}/{name}"] = folder / name
    return files
