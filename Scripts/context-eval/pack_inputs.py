"""Archive the registered baseline tree and the exact files used by deployment trials."""

import json
from pathlib import PurePosixPath
import subprocess
import sys

from trial import REG, ROOT, SPEC, git


def pack_inputs(output):
    baseline = SPEC["baseline"]
    objects = {baseline, git(ROOT, "rev-parse", baseline + "^{tree}").decode().strip()}
    for entry in git(ROOT, "ls-tree", "-rtz", baseline).split(b"\0"):
        if entry:
            header, _ = entry.split(b"\t", 1)
            objects.add(header.split()[2].decode())
    for name in ("focused", "routing"):
        registration = json.loads(REG.with_name(f"{name}-registration.json").read_bytes())
        revision = registration["deployment"]
        objects.add(revision)
        objects.add(git(ROOT, "rev-parse", revision + "^{tree}").decode().strip())
        for source in registration["overlays"].values():
            path = PurePosixPath(source)
            for part in (path, *path.parents):
                if part != PurePosixPath("."):
                    objects.add(git(ROOT, "rev-parse", f"{revision}:{part}").decode().strip())
    subprocess.run(["git", "-C", ROOT, "pack-objects", "--stdout", "--threads=1",
                    "--no-reuse-object", "--no-reuse-delta"],
                   input=("\n".join(sorted(objects)) + "\n").encode(), stdout=output, check=True)


if __name__ == "__main__":
    pack_inputs(sys.stdout.buffer)
