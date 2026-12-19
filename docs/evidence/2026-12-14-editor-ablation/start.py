import os
import subprocess
import sys
import time

limit = int(sys.argv[2])
for _ in range(limit // 10):
    print(time.strftime('%H:%M:%S'), 'cooldown', os.getloadavg(), flush=True)
    if os.getloadavg()[0] <= 8:
        break
    time.sleep(10)
subprocess.run([sys.executable, 'measure.py', sys.argv[1]], check=True)
