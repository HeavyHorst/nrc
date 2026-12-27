"""Look for one complete real-time order of a bounded application history."""
import json
from pathlib import Path
import re

from model_hunts import bfs, bfs_result
from run_browser_recovery import vector


CONFIG = 'INIT BeginTrace\nNEXT AdvanceTrace\nINVARIANT Missing\n'


def inputs(name, rows, model, bad):
    # Keep the original clock values alongside the ranked TLC input. A rejected
    # history must exhaust the search, not fail to parse or time out.
    if not rows or not bad:
        raise ValueError(f'{name}: missing observations or controls')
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
        module = rf'''---- MODULE IntervalTrace ----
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
'''
        yield control, label, module, pairs, overlaps


def check_intervals(runner, spec, output, report, name, rows, model, bad):
    trace = spec/'IntervalTrace.tla'
    for control, label, module, pairs, overlaps in inputs(name, rows, model, bad):
        trace.write_text(module)
        (output/(label+'.tla')).write_text(module)
        search = bfs(runner, trace, CONFIG, output, label, None if control else 'Missing')
        if control:
            result['negative'][control] = search
            continue
        states = json.loads((output/(label+'.log.trace.json')).read_text())['counterexample']['state']
        order = [state['chosen'] for _, state in states[1:]]
        if sorted(order) != list(range(1, len(rows)+1)):
            raise ValueError(f'{label}: incomplete linearization')
        result = dict(rows=rows, order=order, overlaps=overlaps, pairs=pairs, negative={})
    report.setdefault('intervals', {})[name] = result


def receipt(output, label, area, code):
    log = output/(label+'.log')
    text = log.read_text()
    record = json.loads((output/(label+'.log.run.json')).read_text())
    command = record['command']
    if not isinstance(command, list) or len(command) != 13:
        raise ValueError(f'{label}: invalid TLC command')
    # Reports may have moved. Bind the original paths to one another, but
    # never open a path supplied by a receipt or execute its command.
    original = Path(command[-2]).parent
    paths = dict(log=str(original/log.name), receipt=str(original/(label+'.log.run.json')))
    runner = [json.loads(line) for line in (output/(label+'.runner')).read_text().splitlines()]
    cwd = Path(record['cwd'])
    if (record['exit_code'] != code or runner != [paths, dict(paths, exit_code=code)]
            or Path(command[0]).name != 'java' or command[1:3] != ['-Xmx256m', '-cp']
            or command[4:] != ['tlc2.TLC', '-workers', '1', '-dumptrace', 'json',
                              paths['log']+'.trace.json', '-config', str(original/(label+'.cfg')), 'IntervalTrace.tla']
            or not cwd.is_absolute() or not str(cwd).endswith('/test/model_check/'+area)
            or f'Parsing file {cwd}/IntervalTrace.tla\n' not in text
            or f"[pid: {record['pid']}]" not in text or 'Finished in ' not in text):
        raise ValueError(f'{label}: inconsistent interval receipt or log')
    if code and (f"CounterExample written: {paths['log']}.trace.json" not in text
                 or 'Model checking completed. No error has been found.' in text):
        raise ValueError(f'{label}: missing interval witness log')
    return text


def recheck_intervals(output, area, name, rows, model, bad, evidence, states):
    """Reconstruct inputs and verify the stored searches without running TLC."""
    if rows != evidence['rows'] or evidence['negative'].keys() != bad.keys():
        raise ValueError(f'{name}: interval history or controls differ from report')
    for control, label, module, pairs, overlaps in inputs(name, rows, model, bad):
        source = output/(label+'.tla')
        if source.read_text() != module or (output/(label+'.cfg')).read_text() != CONFIG:
            raise ValueError(f'{label}: interval inputs differ from raw trace')
        code = 0 if control else 12
        log = receipt(output, label, area, code)
        result = bfs_result(source, CONFIG, output/(label+'.log'), label, None if control else 'Missing', code)
        witness = output/(label+'.log.trace.json')
        if control:
            if witness.exists() or 'Error:' in log or result != evidence['negative'][control]:
                raise ValueError(f'{label}: inconsistent negative interval search')
            continue
        order = evidence['order']
        if (sorted(order) != list(range(1, len(rows)+1)) or len(states) != len(rows)+1
                or (pairs, overlaps) != (evidence['pairs'], evidence['overlaps'])
                or [int(x) for x in re.findall(r'^/\\ chosen = (\d+)$', log, re.M)] != [0, *order]):
            raise ValueError(f'{label}: inconsistent interval order or coverage')
        document = json.loads(witness.read_text())
        if document['vars'] != ['pendingCalls', 'currentState', 'chosen']:
            raise ValueError(f'{label}: incorrect interval variables')
        trace = document['counterexample']
        path, edges = trace['state'], trace['action']
        pending = set(order)
        if len(path) != len(states) or len(edges) != len(rows):
            raise ValueError(f'{label}: incomplete interval witness')
        for i, chosen in enumerate([0, *order]):
            if i:
                before, action, after = edges[i-1]
                if (before != path[i-1] or after != path[i] or action['name'] != 'AdvanceTrace'
                        or action['location']['module'] != 'IntervalTrace'
                        or any(rows[j-1][2] <= rows[chosen-1][1] for j in pending)):
                    raise ValueError(f'{label}: disconnected or ineligible interval step')
                pending.remove(chosen)
            if path[i] != [i+1, dict(chosen=chosen, pendingCalls=sorted(pending), currentState=states[i])]:
                raise ValueError(f'{label}: wrong interval witness state {i}')
