import csv
import os
import sys
import time
from pathlib import Path

from measure import run, series, collect, header

root = Path(__file__).resolve().parent
folder = root / 'quiet'
folder.mkdir(exist_ok=True)
with (root / 'quiet.tsv').open('w') as output:
    writer = csv.writer(output, delimiter='\t', lineterminator='\n')
    writer.writerow(header)
    deadline = time.monotonic() + 600
    for index, arm in enumerate(series['pair'], 1):
        prefix = folder / f'{index:02}-{arm}'
        if not prefix.with_suffix('.err').exists():
            while os.getloadavg()[0] > 10:
                if time.monotonic() > deadline:
                    sys.exit('Launch threshold did not clear within the session.')
                print('Waiting', time.strftime('%H:%M:%S'), os.getloadavg()[0], flush=True)
                time.sleep(10)
            run(arm, prefix)
        writer.writerows(collect(arm, index, prefix))
        output.flush()
