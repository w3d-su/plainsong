"""Retrospective check of positions 1 to 3, without changing either historical E9 receipt."""
from pathlib import Path
import csv,gzip,hashlib,json,runpy,sys
d=Path(__file__).resolve().parent
module=runpy.run_path(str(d.parent/'2026-12-20-export-render-and-typing'/'audit-typing.py'))
w=csv.writer(sys.stdout,delimiter='\t',lineterminator='\n')
w.writerow(['series','arm','product','rounds','n','controlP95','cancelP95','controlLate','cancelLate','upper','within1ms','shareWithin1pt','below16'])
for which,label in [('2026-12-20-export-render-and-typing','e9-'),(d.name,'')]:
    for arm in (['baseline','candidate'] if label else ['candidate','integrated']):
        base=d.parent/which if label else d/'typing'
        stem=base/(label+arm)
        proof=json.loads(stem.with_suffix('.json').read_bytes())
        raw=gzip.decompress(stem.with_suffix('.log.gz').read_bytes())
        assert hashlib.sha256(raw).hexdigest()==proof['recordsSHA256']
        seen=set()
        for row in raw.splitlines():
            if not row.startswith(module['PREFIX']):continue
            r=json.loads(row[len(module['PREFIX']):])
            info=r['summary']
            if info['scenario']!='sameDocument':continue
            assert len(info['comparisons'])==1 and len(r['rounds'])==16
            assert info['product'] not in seen
            seen.add(info['product'])
            groups=[[],[]]
            for pair in r['rounds']:
                assert pair['outcome']=='cancelledWithoutWriting' and pair['exportArm'][0]['exportActiveAtStart']
                for k,g in zip(('withoutExport','exportArm'),groups):
                    keys=pair[k][1:4]
                    assert [q['position'] for q in keys]==[1,2,3]
                    g.append([q['handlerMilliseconds'] for q in keys])
            a,b=[module['distribution'](sum(g,[])) for g in groups]
            delta=module['interval'](*groups)
            assert a['count']==b['count']==48
            w.writerow([which[:10],arm,info['product'],16,48,round(a['p95'],3),round(b['p95'],3),*[sum(t>=16 for t in sum(v,[])) for v in groups],
                        round(delta['upper'],3),int(delta['upper']<=1),int(b['overBudgetShare']<=a['overBudgetShare']+.01),int(b['p95']<16)])
        assert seen=={'html','pdf'}
