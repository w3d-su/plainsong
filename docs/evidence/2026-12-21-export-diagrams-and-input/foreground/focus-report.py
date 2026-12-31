"""Replay the independent cold-window check, keeping every due time and observed focus."""
import gzip,json,math,statistics,collections
from pathlib import Path
d=Path(__file__).resolve().parent
builds=json.loads((d/'builds.json').read_bytes())
runs=json.loads(gzip.decompress((d/'events.json.gz').read_bytes()))
schedule=(d/'order.txt').read_text().split()
assert len(runs)==len(schedule)==32 and [r['mode'] for r in runs]==schedule
assert all(len(set(schedule[i:i+4]))==4 for i in range(0,32,4))
for f in ('InputWindowProbe396.swift','Probe396.txt'):
    assert builds['main']['hashes'][f]==builds['pdf']['hashes'][f]
groups=collections.defaultdict(list)
for n,row in enumerate(runs):
    m=row['mode']
    arm,act=m.split('-')
    x=row['data']
    assert row['slot']==n+1 and row['load']<=(14 if n else 6)
    assert x['requested']==act and x['id']==builds[arm]['id']
    assert 0<x['inspected']<=x['ready']<=x['finish'] and x['omissions']==160 and x['bytes']>0 and x['pages']>0
    for phase in ('idle','pdf'):
        events=[e for e in x['events'] if e['phase']==phase]
        assert len(events)>=32 and len(events)%2==0
        for j,e in enumerate(events):
            due=e['deadline']
            assert e['index']==j and due==40+j*80 and e['displayed']>e['began']>=e['armed']
            assert e['instructions']>0 and e['p']+e['e']>0 and e['cpu']>0
            labels=['first32'] if j<32 else ['extra']
            if j<2:labels.append('first2')
            elif j<32:labels.append('sustained')
            if due==1960:labels.append('1960')
            if phase=='pdf':
                diff=due-x['finish']
                if diff<0:
                    labels.append('active')
                    if j>=2:labels.append('active2')
                else:
                    labels.append('after')
                    if diff<600: labels.append('after600')
                    labels.append(('0-160','160-320','320-480','480+')[min(3,int(diff/160))])
            for k in labels: groups[m,phase,k].append((e,x))
def mid(a):return '%.3f'%statistics.median(a)
def pct(a):return '%.3f'%sorted(a)[math.ceil(.95*len(a))-1]
print(*'arm phase group n p50 p95 late majorityE active key responder visible armedLate cpu50 instrM queue50 hand50 display50 finish50 write50'.split(),sep='\t')
for (arm,phase,k),pairs in sorted(groups.items()):
    events=[e for e,x in pairs]
    times=[e['displayed']-e['deadline'] for e in events]
    print(arm,phase,k,len(times),mid(times),pct(times),sum(t>=16 for t in times),sum(e['e']>e['p'] for e in events),
          *(sum(e[key] for e in events) for key in ('active','key','responder','visible')),
          sum(e['armed']>e['deadline'] for e in events),mid([e['cpu'] for e in events]),mid([e['instructions']/1e6 for e in events]),mid([e['began']-e['deadline'] for e in events]),mid([e['hand'] for e in events]),mid([e['displayed']-e['began']-e['update'] for e in events]),
          mid([x['finish'] for e,x in pairs]) if phase=='pdf' else '-',mid([x['finish']-x['ready'] for e,x in pairs]) if phase=='pdf' else '-',sep='\t')
