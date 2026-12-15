import fcntl
import subprocess
import sys
import time

with open('/private/tmp/plainsong-xcodebuild-test.lock', 'a') as lease:
    print('request', time.ctime(), flush=True)
    fcntl.flock(lease, fcntl.LOCK_EX)
    print('acquired', time.ctime(), flush=True)
    sys.exit(subprocess.call(sys.argv[1:]))
