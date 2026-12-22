"""One hosted launch per (arm, role) entry. Same binaries, inputs and schedule. Only the kernel scheduling role changes.
usage: run.py <output dir> <short|full> <max load> arm:role [arm:role ...]   role: asis | focal"""
import fcntl, json, os, subprocess, sys, time
from pathlib import Path
import analyze
from replay import LOCK, SETTINGS
HERE = Path(__file__).resolve().parent
out, size, ceiling, plan = Path(sys.argv[1]), sys.argv[2], float(sys.argv[3]), sys.argv[4:]
out.mkdir(parents=True, exist_ok=True)
log = out / "launches.jsonl"
done = sum(1 for _ in log.open()) if log.exists() else 0
root = HERE / os.environ.get("ROLEX_PRODUCTS", ".")
failures = 0
for n, entry in enumerate(plan, 1):
    if n <= done: continue
    arm, role = entry.split(":")
    folder = root / arm
    spec = next(folder.glob("PerformanceTests_*.xctestrun"))
    app = folder / "Release/Plainsong.app/Contents/MacOS/Plainsong"
    stop = time.monotonic() + float(os.environ.get("ROLEX_PATIENCE", "1500"))
    lease = open(LOCK, "a")
    while True:
        # Hold the shared Xcode lock only for a launch, never while waiting for someone else's work.
        fcntl.flock(lease, fcntl.LOCK_EX)
        load = os.getloadavg()[0]
        busy = subprocess.run(["pgrep", "-x", "xcodebuild|swift-frontend|swift-build|clang|ld"], capture_output=True, text=True).stdout.split()
        if not busy and load <= ceiling: break
        fcntl.flock(lease, fcntl.LOCK_UN)
        if time.monotonic() > stop: sys.exit(f"admission timeout load={load} busy={busy}")
        time.sleep(5)
    with lease:
        name = out / f"launch-{n:02}-{arm}-{role}.log"
        env = dict(os.environ, TEST_RUNNER_PLAINSONG_EXPORT_INPUT="1", TEST_RUNNER_PLAINSONG_FULL_PDF="1" if size == "full" else "0")
        for key, value in json.loads(os.environ.get("ROLEX_ENV", "{}")).items(): env["TEST_RUNNER_" + key] = value
        watcher = subprocess.Popen([HERE / "watch", app, "1" if role == "focal" else "-1", "150"], stdout=subprocess.PIPE, text=True)
        began = time.time()
        with name.open("wb") as stream:
            code = subprocess.run(["xcodebuild", "-xctestrun", str(spec), *SETTINGS, "-derivedDataPath", str(HERE / "DD"),
                                   "test-without-building", "-only-testing:PerformanceTests/" + analyze.CASE],
                                  cwd=HERE, env=env, stdout=stream, stderr=subprocess.STDOUT, timeout=400).returncode
        roles = watcher.communicate(timeout=30)[0].strip().splitlines()
    try:
        rows = analyze.extract(name, folder / analyze.HOST); analyze.parse(rows, arm, size == "full"); error = None
    except Exception as problem:
        rows, error = [], repr(problem); failures += 1
    with log.open("a") as stream:
        stream.write(json.dumps(dict(n=n, arm=arm, role=role, load=load, seconds=round(time.time() - began, 1), code=code, roles=roles, error=error, rows=rows)) + "\n")
    print(n, arm, role, f"load={load:.1f}", f"{time.time()-began:.0f}s", "code", code, "|", " ; ".join(roles), "|", error or "ok", flush=True)
    if failures >= 2: sys.exit("stopping after two failed launches")
subprocess.run(["rm", "-rf", str(HERE / "DD/Logs")])
