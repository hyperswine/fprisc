"""Compare real scheduler traces before timing the callback-free loop."""
from pathlib import Path
from statistics import median
from subprocess import run
import os
import tempfile

def trial(chunk, count, initial, weight, trace=True):
    env = dict(os.environ, FPR_HARTS='1', STEPS=str(count), INITIAL=str(initial), WEIGHT=str(weight))
    for name, on in [('CHUNK', chunk), ('TRACE', trace)]:
        env.pop(name, None)
        if on:
            env[name] = '1'
    p = run([exe], env=env, check=True, capture_output=True, text=True, timeout=10)
    lines = p.stdout.splitlines()
    return lines[:-1], int(lines[-1].split('=')[1])

with tempfile.TemporaryDirectory() as work:
    exe = Path(work) / 'probe'
    run(['./fpr','build','tests/fuel-chunks/turn.fpr','--with','tests/fuel-chunks/probe.c','-o',exe],
        env=dict(os.environ,FPR_HOME=os.getcwd()),check=True)
    pairs = 0
    for cost in [1, 17]:
        for steps in [0, 1, 31, 32, 33, 240007]:
            for start in [0, 1, cost, cost+1, 31*cost, 32*cost, 33*cost]:
                ref, _ = trial(False, steps, start, cost)
                actual, _ = trial(True, steps, start, cost)
                assert ref == actual, (steps,start,cost,ref,actual)
                if steps == 240007:
                    switches = int(actual[-1].split('switches=')[1].split()[0])
                    assert switches > 2
                pairs += 1
    print(pairs, 'matched pairs')
    for cost in [1,17]:
        times = [[],[]]
        for i in range(12):
            rows = []
            for chunk in [i%2,1-i%2]:
                row, ns = trial(chunk, 10000000, 99999, cost, False)
                rows.append(row)
                if i: times[chunk].append(ns)
            assert rows[0] == rows[1]
        a,b = map(median,times)
        print(f'weight {cost}: scalar {a/1e6:.3f} ms, chunk {b/1e6:.3f} ms, {a/b:.2f}x')
