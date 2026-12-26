"""Reconstruct the diagnostic-only Release input in a new directory."""

import argparse
import gzip
import hashlib
import os
from pathlib import Path
import runpy
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
MAIN = "5afbfd3fa1935ebd63a22a617bf5db7a65d969a7"
COMPARE = HERE.parents[1] / "2026-12-15-pdf-export-input/compare.py"
LAYERS = ["base", "diagnostic", "phase", "cold", "sweep", "lifetime", "shutdown"]
BUNDLE = "App/Resources/preview/bundle.js"
SHA = "2cad88dbdcae81c81eaed79c82c65ba5c8c22cba24910fe986370fcbaf03a9ca"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("layer", choices=LAYERS)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    dest = args.destination.resolve()
    dest.mkdir()
    source = dest / "source"
    bench = runpy.run_path(str(COMPARE))
    with tempfile.TemporaryDirectory() as temp:
        inputs, _ = bench["load_harness"](Path(temp))
        inputs.prepare(source)
        bench["overlay"](source, inputs.MAIN, MAIN)
        bench["supply_observer"](source, inputs)
    web = (bench["ROOT"] / BUNDLE).read_bytes()
    if hashlib.sha256(web).hexdigest() != SHA:
        raise ValueError("Rebuild the matching preview bundle from the diagnostic revision first")
    (source / BUNDLE).write_bytes(web)
    for name in LAYERS[:LAYERS.index(args.layer) + 1]:
        data = gzip.decompress((HERE / f"{name}.patch.gz").read_bytes())
        subprocess.run(["git", "apply", "--whitespace=error", "-"], cwd=source, check=True, input=data,
                       env={**os.environ, "GIT_CEILING_DIRECTORIES": str(dest)})
    print(source)


if __name__ == "__main__":
    main()
