from pathlib import Path
import csv
import os
import statistics
import subprocess
import sys
import time

root = Path(__file__).resolve().parent
factorial = 'none TCM C TM TC M T CM PCMT P'.split()
series = {'factorial': factorial + factorial[::-1],
          'repeat': 'none TCM TM C CM T TC M'.split(),
          'style': 'P PCM PCMT PCMT PCM P'.split(),
          'verify': ('main before candidate candidate before main '
                     'before main candidate candidate main before').split(),
          'pair': 'main candidate candidate main candidate main main candidate'.split()}
scenarios = ('heading', 'letter', 'lf', 'return', 'tail')
header = ('launch arm load1 scenario action index update_ms display_ms handler_ms handler_cpu_ms cpu_ms '
          'updates handler_ins handler_p handler_e rest_ins rest_p rest_e').split()


def run(arm, prefix):
    variant = arm in factorial or arm == 'PCM'
    folder = 'ab' if variant else arm
    args = ['xcrun', 'xctest', '-XCTest', 'AppBackedEditorPerformanceTests/testReviewTyping',
            str(root / folder / 'PerformanceTests.xctest')]
    load = os.getloadavg()[0]
    print(prefix.name, time.strftime('%H:%M:%S'), 'load', round(load, 2), flush=True)
    with prefix.with_suffix('.out').open('w') as log, prefix.with_suffix('.err').open('w') as err:
        log.write(f'LOAD {load:.2f}\n')
        log.flush()
        subprocess.run(args, cwd=root, stdout=log, stderr=err, check=True, timeout=100,
                       env={**os.environ, 'REVIEW_384': arm if variant else ''})


def collect(arm, index, prefix):
    lines = prefix.with_suffix('.out').read_text(errors='replace').splitlines()
    assert 'Executed 1 test, with 0 failures' in prefix.with_suffix('.err').read_text(), prefix
    rows = [[index, arm, lines[0].split()[1], *line.split()[1:]] for line in lines if line.startswith('REVIEW384 ')]
    assert all(len(r) == len(header) and int(r[11]) > 0 and int(r[12]) > 0 and int(r[15]) > 0 for r in rows)
    assert [(r[3], r[4], int(r[5])) for r in rows] == [
        (s, 'insert' if i % 2 == 0 else 'delete', i) for s in scenarios for i in range(2, 26)]
    return rows


if __name__ == '__main__':
    name = sys.argv[1]
    order = series[name]
    directory = root / name
    directory.mkdir(exist_ok=True)
    with (root / f'{name}.tsv').open('w') as output:
        writer = csv.writer(output, delimiter='\t', lineterminator='\n')
        writer.writerow(header)
        for index, arm in enumerate(order, 1):
            prefix = directory / f'{index:02}-{arm}'
            if '--read' not in sys.argv and not ('--resume' in sys.argv and prefix.with_suffix('.err').exists()):
                run(arm, prefix)
            rows = collect(arm, index, prefix)
            print('display', *(round(statistics.median(float(r[7]) for r in rows if r[3] == s), 3)
                               for s in scenarios), 'miss', sum(float(r[7]) >= 16 for r in rows), flush=True)
            writer.writerows(rows)
            output.flush()
