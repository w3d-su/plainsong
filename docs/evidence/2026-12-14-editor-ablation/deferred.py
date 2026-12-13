import csv
import gzip
from pathlib import Path
from statistics import median
import sys
from measure import run, collect, scenarios


def prepare():
    source = Path('ReviewTyping.swift').read_text()
    setup = '''
            let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: view))
            var span = 0
            let record: @MainActor () -> Void = {
                if storage.editedMask == .editedAttributes { span += storage.editedRange.length }
            }
            let observer = NotificationCenter.default.addObserver(
                forName: NSTextStorage.willProcessEditingNotification, object: storage, queue: nil
            ) { _ in
                MainActor.assumeIsolated { record() }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            var later = initial
'''
    source = source.replace('            var previous: Int?',setup+'            var previous: Int?')
    wait = '                try await Task.sleep(for: .milliseconds(80))'
    source = source.replace(wait, '''                span = 0
                let after = ExportTypingBusyMonitor.threadCPUMilliseconds()
''' + wait + '''
                let deferred = ExportTypingBusyMonitor.threadCPUMilliseconds() - after
                XCTAssertTrue(counters.readLevels(into: &later))
                if index >= 2 {
                    let advanced = editor.coordinator.lastAppliedHighlightRevision != previous ? 1 : 0
                    let extra = later[0] + later[4] - finished[0] - finished[4]
                    print("DEFERRED \\(scenario) \\(index) \\(span) \\(advanced) \\(deferred) \\(extra)")
                }''')
    Path('ab/PerformanceTests/ReviewTyping.swift').write_text(source)


def trace():
    directory = Path('trace')
    directory.mkdir(exist_ok=True)
    with open('trace.tsv','w') as output:
        writer = csv.writer(output, delimiter='\t', lineterminator='\n')
        writer.writerow('launch arm load1 scenario index display_ms handler_p handler_e immediate_ins attribute_units advanced later_cpu_ms later_ins'.split())
        for index, arm in enumerate(['PCM','PCMT','PCMT','PCM'],1):
            prefix = directory / f'{index:02}-{arm}'
            if '--read' not in sys.argv:
                run(arm,prefix)
            rows = collect(arm,index,prefix)
            later = [line.split()[1:] for line in prefix.with_suffix('.out').read_text().splitlines()
                     if line.startswith('DEFERRED ')]
            assert len(later)==len(rows)
            for now, rest in zip(rows,later):
                assert rest[:2]==[now[3],now[5]]
                writer.writerow([*now[:4],now[5],now[7],now[13],now[14],int(now[12])+int(now[15]),*rest[2:]])


def summarize():
    reader = gzip.open if sys.argv[-1].endswith('.gz') else open
    with reader(sys.argv[-1], 'rt') as table:
        rows = list(csv.DictReader(table, delimiter='\t'))
    for scenario in scenarios:
        for arm in ('PCM','PCMT'):
            group = [r for r in rows if r['scenario']==scenario and r['arm']==arm]
            print(scenario,arm,len(group),'advanced',sum(int(r['advanced']) for r in group),
                  'span, display ms, later CPU ms, immediate M, later M, combined M',
                  *(round(median(float(r[k]) for r in group),3) for k in ['attribute_units','display_ms','later_cpu_ms']),
                  *(round(median(int(r[k]) for r in group)/1e6,3) for k in ['immediate_ins','later_ins']),
                  round(median(int(r['immediate_ins'])+int(r['later_ins']) for r in group)/1e6,3))


if __name__=='__main__':
    if sys.argv[1]=='prepare':
        prepare()
    elif sys.argv[1]=='trace':
        trace()
    else:
        summarize()
