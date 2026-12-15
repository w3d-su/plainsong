import csv
import gzip
import math
import statistics as stats
import sys
from measure import scenarios, factorial


def read(path):
    reader = gzip.open if path.endswith('.gz') else open
    with reader(path, 'rt') as table:
        rows = list(csv.DictReader(table, delimiter='\t'))
    for r in rows:
        for key in r.keys() - {'arm', 'scenario', 'action'}:
            r[key] = float(r[key])
        r.update(wait=r['display_ms']-r['handler_ms'],
                 rest_cpu=r['cpu_ms']-r['handler_cpu_ms'],
                 off_cpu=r['display_ms']-r['cpu_ms'],
                 e=r['handler_e']>r['handler_p'],
                 rest_ghz=(r['rest_e']+r['rest_p'])/1e6/(r['cpu_ms']-r['handler_cpu_ms']),
                 work=(r['rest_ins']+r['handler_ins'])/1e6,
                 miss=r['display_ms']>=16)
    return rows


def median(rows, k):
    return stats.median(r[k] for r in rows) if rows else float('nan')


def report(rows, arms):
    print('arm n display p95 misses handler rest handlerCPU restCPU offCPU handlerM restM updates handler-E-count P-ms E-ms')
    for a in arms:
        sub = [r for r in rows if r['arm']==a]
        if not sub:
            continue
        p95=sorted(r['display_ms'] for r in sub)[math.ceil(.95*len(sub))-1]
        print(a, len(sub), round(median(sub,'display_ms'),3),round(p95,3),sum(r['miss'] for r in sub),
              *(round(median(sub,k),3) for k in ['handler_ms','wait','handler_cpu_ms','rest_cpu','off_cpu']),
              *(round(median(sub,k)/1e6,2) for k in ['handler_ins','rest_ins']),
              round(stats.mean(r['updates'] for r in sub),2),sum(r['e'] for r in sub),
              *(round(median([r for r in sub if r['e']==flag],'display_ms'),3) for flag in [False,True]))


def effects(rows):
    for flag in 'TCMP':
        controls = [a for a in factorial[:8] if flag not in a] if flag!='P' else ['none','TCM']
        print('effect',flag,'delta display, handler, rest, cpu, instructions M, %E points, misses, slower pairs')
        for scenario in scenarios:
            group = [r for r in rows if r['scenario']==scenario]
            pairs = []
            for a in controls:
                b = next(t for t in factorial if set(t)==set(a.replace('none','')+flag))
                for first in (True,False):
                    pair = [[r for r in group if r['arm']==x and (r['launch']<=len(factorial))==first] for x in [a,b]]
                    if all(pair):
                        pairs.append(pair)
            if pairs:
                print(scenario, len(pairs), *(round(stats.mean(median(b,k)-median(a,k) for a,b in pairs),3)
                      for k in ('display_ms','handler_ms','wait','cpu_ms','work')),
                      round(stats.mean(stats.mean(r['e'] for r in b)-stats.mean(r['e'] for r in a) for a,b in pairs)*100,1),
                      sum(sum(r['miss'] for r in b)-sum(r['miss'] for r in a) for a,b in pairs),
                      sum(median(b,'display_ms') > median(a,'display_ms') for a,b in pairs))


if __name__ == '__main__':
    rows = read(sys.argv[1])
    arms = list(dict.fromkeys(r['arm'] for r in rows))
    print('Load', min(r['load1'] for r in rows), max(r['load1'] for r in rows))
    report(rows,arms)
    for scenario in scenarios:
        for action in (('both','insert','delete') if '--actions' in sys.argv else ('both',)):
            print(scenario,action)
            report([r for r in rows if r['scenario']==scenario and action in ('both',r['action'])],arms)
    if 'none' in arms:
        effects(rows)
        for flag in 'TCM':
            for enabled in (False,True):
                sub=[r for r in rows if 'P' not in r['arm'] and (flag in r['arm'])==enabled]
                print(flag,enabled,len(sub),'misses',sum(x['miss'] for x in sub),
                      'handler E',sum(x['e'] for x in sub),'rest GHz',round(median(sub,'rest_ghz'),3),
                      'updates',sum(x['updates'] for x in sub))
