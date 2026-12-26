"""Look for one complete real-time order of a bounded application history."""
import json

from model_hunts import bfs
from run_browser_recovery import vector


def check_intervals(runner, spec, output, report, name, rows, model, bad):
    # Keep the original clock values alongside the ranked TLC input. A rejected
    # history must exhaust the search, not fail to parse or time out.
    if not rows or not bad:
        raise ValueError(f'{name}: missing observations or controls')
    result = {}
    for control, history in [('', rows), *bad.items()]:
        label = 'interval_'+name+('_'+control if control else '')
        if len(history) != len(rows):
            raise ValueError(f'{label}: changed operation count')
        previous = {}
        pairs = overlaps = 0
        for i, row in enumerate(history):
            if len(row) < 4 or any(type(n) is not int or n < 0 for n in row):
                raise ValueError(f'{label}: invalid observation {row}')
            owner, start, stop = row[:3]
            if start >= stop or start < previous.get(owner, 0):
                raise ValueError(f'{label}: invalid owner interval {row}')
            previous[owner] = stop
            for peer, begin, end, *_ in history[:i]:
                if peer != owner:
                    pairs += 1
                    overlaps += max(begin, start) < min(end, stop)
        if not control and not overlaps:
            raise ValueError(f'{label}: no concurrent calls')
        ranks = {t: i for i, t in enumerate(sorted({t for r in history for t in r[1:3]}))}
        log = ',\n'.join(vector([r[0], ranks[r[1]], ranks[r[2]], *r[3:]]) for r in history)
        trace = spec/'IntervalTrace.tla'
        trace.write_text(rf'''---- MODULE IntervalTrace ----
EXTENDS Naturals, Sequences, FiniteSets
{model}
Calls == <<{log}>>
VARIABLES pendingCalls, currentState, chosen
BeginTrace == /\ pendingCalls = DOMAIN Calls /\ currentState = Initial /\ chosen = 0
\* Each owner is sequential. Touching intervals also have a fixed order.
Eligible(i) == \A j \in pendingCalls : Calls[j][3] > Calls[i][2]
AdvanceTrace == \/ \E i \in pendingCalls :
                     /\ Eligible(i)
                     /\ currentState' \in Apply(currentState, Calls[i])
                     /\ pendingCalls' = pendingCalls \ {{i}}
                     /\ chosen' = i
                \/ UNCHANGED <<pendingCalls, currentState, chosen>>
Missing == ~(pendingCalls = {{}} /\ Accept(currentState))
====
''')
        (output/(label+'.tla')).write_text(trace.read_text())
        search = bfs(runner, trace, 'INIT BeginTrace\nNEXT AdvanceTrace\nINVARIANT Missing\n',
                     output, label, None if control else 'Missing')
        if control:
            result['negative'][control] = search
            continue
        states = json.loads((output/(label+'.log.trace.json')).read_text())['counterexample']['state']
        order = [state['chosen'] for _, state in states[1:]]
        if sorted(order) != list(range(1, len(rows)+1)):
            raise ValueError(f'{label}: incomplete linearization')
        result = dict(rows=rows, order=order, overlaps=overlaps, pairs=pairs, negative={})
    report.setdefault('intervals', {})[name] = result
