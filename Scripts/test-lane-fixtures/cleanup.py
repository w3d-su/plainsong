import os
import signal
import subprocess
import sys
import time
from pathlib import Path


def finish(_number, _frame):
    with Path(f"cleaning-{name}").open("a") as received:
        received.write("SIGTERM\n")
    time.sleep(0.6)
    Path(f"cleaned-{name}").touch()
    sys.exit(0)


def spawn_on_term(_number, _frame):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    child = subprocess.Popen([sys.executable, __file__, f"{name}-late"])
    spawned = Path(f"spawned-{name}.tmp")
    spawned.write_text(str(child.pid))
    spawned.rename(f"spawned-{name}.pid")
    sys.exit(child.wait())


if __name__ == "__main__":
    name = sys.argv[1]
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    signal.signal(signal.SIGTERM, spawn_on_term if sys.argv[2:] == ["--spawn-on-term"] else finish)
    os.setpgid(0, 0)
    ready = Path(f"sleeper-{name}.tmp")
    ready.write_text(str(os.getpid()))
    ready.rename(f"sleeper-{name}.pid")
    time.sleep(60)
