"""Build Release PerformanceTests products for main and for a candidate merged with main.
Same pinned test sources for both arms. usage: buildnew.py <repo> <out dir> <main rev> <candidate rev> <SourcePackages>"""
import datetime, fcntl, importlib.util, json, os, shutil, subprocess, sys, tempfile, time, types
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import generated_merge
repo, out, main, head, packages = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), *sys.argv[3:5], Path(sys.argv[5]).resolve()
spec = importlib.util.spec_from_file_location("compare", repo / "docs/evidence/2026-12-15-pdf-export-input/compare.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
for k in ("GITHUB_ACTIONS", "CI", "TEST_RUNNER_CI"): os.environ.pop(k, None)
began = time.time()
def note(*a): print(f"[{time.time()-began:5.0f}s]", *a, flush=True)
with tempfile.TemporaryDirectory() as temp:
    inputs, replay = m.load_harness(Path(temp))
    main, head = (m.git("rev-parse", "--verify", r + "^{commit}").decode().strip() for r in (main, head))
    base = m.git("merge-base", main, head).decode().strip()
    assert base == m.BASE, base
    assert not m.git("diff", "--name-only", base, main, "--", "Package.resolved", ":(glob)Packages/*/Package.swift", "Fixtures")
    out.mkdir(); work, built = out / "work", out / "built"; work.mkdir(); built.mkdir()
    with open(replay.LOCK, "a") as lock:
        # Wait for other sessions' compilers and tests without holding the shared lock. Give up after 25 minutes.
        quiet = 0
        while True:
            fcntl.flock(lock, fcntl.LOCK_EX)
            busy = subprocess.run(["pgrep", "-x", "xcodebuild|swift-frontend|swift-build|swift-package|clang|ld"], capture_output=True, text=True).stdout.split()
            quiet = 0 if busy else quiet + 1
            if quiet >= 3: break
            fcntl.flock(lock, fcntl.LOCK_UN)
            if time.time() - began > 1500: raise SystemExit("machine stayed busy; nothing built")
            time.sleep(4)
        free = shutil.disk_usage(out).free / 2**30
        if free < 5: raise SystemExit(f"only {free:.1f} GiB free; nothing built")
        note(f"lock held, {free:.1f} GiB free")
        generated_merge.integrate(repo, out / "merge", main, head)
        tree = json.loads((out / "merge/merge.json").read_text())["integratedTree"]; note("integrated tree", tree)
        manifest = dict(main=main, pdf=head, reviewBase=base, integratedTree=tree, harness=m.G, order=m.ORDER, fullPDF=False, products={}, launches=[],
                        fixture=inputs.FIXTURE_SHA, started=datetime.datetime.now().astimezone().isoformat(),
                        macOS=subprocess.check_output(["sw_vers"], text=True).strip(), xcode=subprocess.check_output(["xcodebuild", "-version"], text=True).strip())
        m.build(work, built, manifest, types.SimpleNamespace(packages=packages), inputs, replay); note("built both arms")
    for name in ("analyze.py", "replay.py", "inputs.py"): shutil.copyfile(Path(temp) / name, out / name)
for extra in ("DD", "SPMCache", "SourcePackages", "source"): shutil.rmtree(work / extra, ignore_errors=True)
note("kept", *[str(p) for p in sorted(work.iterdir())])
