"""Audit only the Linux traces that completed both search and temporal replay."""
from collections import Counter
import json
import re
import shutil


# Each row binds code-side observations to event names. Keep the denominator
# independent of the logs: deleting the only observation must leave a gap.
FRAME_FIELDS = {'scope', 'audience', 'size', 'payload'}
GROUP = {
    'submit take finish publish receive release': 'sequence',
    'stage execute finish publish receive release': 'status frames scope audience size payload found failed more write',
    'take': 'counter own_slots', 'finish': 'counter own_writes accepted', 'receive': 'own_slots accepted',
    'stage execute': 'counter autocommit writers', 'execute': 'own_slots', 'finalize commit resolve': 'status',
    'commit resolve': 'counter autocommit', 'receive check': 'counter', 'submit receive release check': 'credits',
    'resolve publish': 'own_slots', 'release': 'own_writes',
    'seal': '', 'rollback': 'counter autocommit', 'finish publish receive release': 'task_id',
}
PORT = {'fill': 'writers frames bytes credits', 'publish': 'counter rows_before rows_after accepted',
        'take': 'write status failed more credits writer_depth reader_depth frames',
        'release': 'counter status failed more credits own_slots', 'check': 'credits bytes writers'}
PORT_DRAIN = 'counter frames writer_depth reader_depth accepted found write more credits'
PORT_TICK = 'counter frames batch tx rx own_slots found more credits'
RING = 'credits kernel rx tx last_rx produced consumed tail'
WAKE = {'claim clear scan': 'found', 'drain': 'counter', 'write poll sample': 'found counter',
        'publish': 'found counter own_slots'}
FIELDS = {
    'sqlite_crash': {'stage replay header sync commit publish receive kill wal recover reopen check': 'value',
                     'receive': 'queue_empty',
                     'commit': 'returned autocommit', 'kill': 'unlocked', 'sync': 'marker', 'reopen': 'retry',
                     'sync recover reopen check': 'history receipts', 'sync recover check': 'floor history_floor'},
    'sqlite_rollback': {'stage': 'frames found autocommit counter',
                        'stage flush result': 'scope audience size payload', 'flush': 'txn_state frames',
                        'observe restart': 'children', 'observe': 'autocommit',
                        'commit reject rollback': 'counter',
                        'commit reject rollback flush': 'status autocommit fault_code',
                        'discard': 'status found', 'restart': 'status counter',
                        'snapshot reread observe': 'counter', 'result': 'autocommit found',
                        'result receive': 'key sequence frames status failed more',
                        'receive': 'counter', 'retry': 'sequence',
                        'receive retry release check': 'credits', 'release check': 'writers counter',
                        'check': 'bytes writer_bytes'},
    'sqlite_transactions': {'execute': 'key sequence status rows_before rows_after ids_before ids_after'},
    'sqlite_executor': {'submit take store finish publish pop receive release': 'key sequence',
                        'store': 'counter own_writes accepted',
                        'execute': 'key sequence status rows_before rows_after',
                        'finish receive': 'counter', 'submit pop receive release empty miss': 'credits',
                        'publish pop': 'own_slots', 'pop receive miss': 'own_bytes', 'empty miss': 'found',
                        'publish pop receive release': 'more failed'},
    'group_commit': {**GROUP, 'observe snapshot': 'counter rows_after writers credits'},
    'concurrent_groups': {**GROUP, 'snapshot reread': 'counter', 'submit take finish publish receive release': 'sequence key',
                          'release': 'own_writes own_slots'},
    'admission': {'write': 'status', 'attempt receive release close check': 'credits bytes writers writer_bytes autocommit',
                  'publish': 'own_slots', 'receive': 'counter sequence write',
                  'attempt receive release': 'own_slots own_bytes own_writes key',
                  'attempt': 'accepted status write counter charge', 'publish receive release': 'key more status failed', 'check': 'counter'},
    'fairness': {'start': '', 'enqueue receive release': 'sequence credits', 'visit': 'counter sequence frames more', 'refill': 'credits',
                 'close': 'credits found', 'refuse': 'sequence credits status',
                 'enqueue visit release refill return': 'own_slots', 'receive': 'counter',
                 'return': 'credits more', 'check': 'counter credits'},
    'stream_return': {'submit receive callback release disconnect stop detach join': 'credits',
                      'publish receive callback release consume': 'status failed more frames',
                      'submit take publish receive consume release join': 'own_slots',
                      'submit receive consume disconnect stop detach join': 'found', 'stop release': 'accepted',
                      'callback': 'found own_slots writers counter accepted write', 'release disconnect join detach': 'counter',
                      'disconnect': 'bytes sequence failed', 'join': 'bytes',
                      'dispose': 'credits more found', 'exit': ''},
    'wakeup': {**WAKE, 'closed decision': 'found', 'partial take': 'found counter own_slots',
               'partial': 'own_bytes', 'exit': '', 'check': 'credits counter'},
    'rearm': {**WAKE, 'pop': 'counter found own_slots', 'pop deliver join': 'own_bytes',
              'deliver refill': 'counter credits', 'deliver': 'writers', 'join': 'own_slots bytes', 'join check': 'credits'},
    'budget': {**PORT, 'refill': 'credits write', 'wave': PORT_DRAIN},
    'event_loop': {**PORT, 'refill': 'credits write', 'pre post': PORT_DRAIN + ' pending_ready',
                   'tick': PORT_TICK, 'poll': 'found more write credits db_ready pending_ready'},
    'starvation': {**PORT, 'submit': 'credits write', 'pre post': PORT_DRAIN, 'tick': PORT_TICK + ' own_writes'},
    'duplex': {'supply select begin rx returned recycle tx end': RING + ' left'},
    'recovery': {'submit resubmit cancel first second retry callback error success retire empty aborted ack late':
                 RING + ' queued retries', 'cancel': 'cancelled', 'callback': 'picked', 'retry': 'sqe', 'retire': 'pending'},
    'close_reuse': {'arm ready detach collect unpin ack data error physical reuse reclaim check':
                    'found accepted failed autocommit more write writers own_slots own_writes writer_bytes bytes counter sequence credits own_bytes frames rows_before rows_after ids_after'},
}


def inventory(model):
    fields = {}
    for actions, names in FIELDS[model].items():
        for op in actions.split():
            fields.setdefault(op, set()).update(names.split())
    return fields


def sensitivity(model, logs):
    # Re-evaluate the actual predicate at the same transition, not a textual
    # search for field names. Only replay uses this extra assertion. Search
    # and all negative controls must run against the untouched matcher.
    sample = logs[0][0]
    rows = []
    for op, fields in inventory(model).items():
        for field in sorted(fields):
            value = sample[field]
            wrong = '~@' if isinstance(value, bool) else '"invalid"' if isinstance(value, str) else '@+1'
            if field == 'bytes' and op == 'fill':
                wrong = '0'  # This observation checks a range, not exact equality.
            guard = f'e.op = "{op}"'
            if field in FRAME_FIELDS:
                guard += ' /\\ e.frames = 1'
            if field == 'task_id':
                guard += ' /\\ e.found'
            rows.append(f'    /\\ ({guard}) => ~Matches(t,[e EXCEPT !.{field} = {wrong}],j)')
    return '\n'.join(rows)


def audit(model, output, cases):
    fields = inventory(model.name)
    # Reconcile the ledger with the replay dispatch (including Ordinary and
    # delegated budget operations), independently of which branches ran.
    modules = ['Match', 'Recovery'] if model.name == 'recovery' else ['Match']
    if model.name not in ('event_loop', 'starvation') and (model/'spec/base.tla').exists():
        modules.append('base')
    source = '\n'.join((model/'spec'/f'{m}.tla').read_text() for m in modules)
    dispatch = set(re.findall(r'(?<![.\w])op = "(\w+)"', source))
    for names in re.findall(r'(?<![.\w])op \\in \{([^}]+)\}', source):
        dispatch.update(re.findall(r'"(\w+)"', names))
    if model.name == 'event_loop':
        dispatch.update(inventory('budget').keys() - {'wave'})  # pre/post call Wave directly
    if dispatch != fields.keys():
        raise RuntimeError(f'Update replay action inventory: {dispatch ^ fields.keys()}')
    paths = {op: [] for op in fields}
    unseen = {op: names.copy() for op, names in fields.items()}
    for name, case in cases.items():
        if not case.get('replay'):
            raise RuntimeError(f'No complete replay: {name}')
        counts = Counter()
        for line in (output / f'Trace_{name}.ndjson').read_text().splitlines():
            for event in json.loads(line):
                op = event['op']
                counts[op] += 1
                missing = fields[op] - event.keys()
                if missing:
                    raise RuntimeError(f'{name}/{op}: missing probe or matcher fields {missing}')
                # A default value in every record is not evidence that the
                # replay ever evaluated a guarded sensitivity assertion.
                active = fields[op].copy()
                if event.get('frames') != 1:
                    active -= FRAME_FIELDS
                if not event.get('found'):
                    active.discard('task_id')
                unseen[op] -= active
                if name not in paths[op]:
                    paths[op].append(name)
        if dict(counts) != case['actions']:
            raise RuntimeError(f'{name}: replay action counts differ from trace')
    gaps = sorted(f'{op}.{field}' for op in paths if paths[op] for field in unseen[op])
    if gaps:
        raise RuntimeError(f'Unexercised replay observations: {gaps}')
    reached = sum(bool(names) for names in paths.values())
    sampled = sum(bool(names and fields[op]) for op, names in paths.items())
    rows = [f'Accepted actions: {reached}/{len(paths)}; {sampled}/{len(paths)} with listed observations.',
            '', 'Replay changes one listed value at a time and requires the matcher to reject it at that step. Frame metadata applies only to a single frame. This checks sensitivity, not data provenance. See the instrumentation spec and harness for source locations and fixture gates.',
            '', '| Action | Observations beyond actor and identity | Accepted replay |', '|---|---|---|']
    for op, names in paths.items():
        rows.append(f'| {op} | {", ".join(sorted(fields[op])) or "event only"} | {", ".join(names) or "not reached"} |')
    rows += ['', '| Scenario | Overlapping pairs / cross-thread pairs |', '|---|---|']
    for name, case in cases.items():
        ratio = case['overlap_ratio']
        quality = 'serial' if ratio is None else f"{case['overlaps']}/{case['cross_thread_pairs']} ({ratio:.2%})"
        rows.append(f'| {name} | {quality} |')
    if model.name == 'sqlite_transactions':
        rows += ['', 'The table counts entire execute_job calls. Search uses the narrower COMMIT and first sqlite3_step intervals.']
        for name, case in cases.items():
            rows.append(f"- {name}: {case['linearization_overlaps']}/{case['cross_thread_pairs']} overlapping commit/snapshot windows. Writer order: {case['writer_order']}. First read nonempty: {case['first_read_nonempty']}.")
    if model.name == 'sqlite_executor':
        rows += ['', 'Concurrent SQL inside transactions (writer job, reader job). These pairs do not replace the full-trace measure above.']
        for name, case in cases.items():
            if 'sql_overlap_pairs' in case:
                rows.append(f"- {name}: {case['sql_overlap_pairs']}")
    (output / 'trace-coverage.md').write_text('\n'.join(rows)+'\n')
    return dict(reached=reached, denominator=len(paths), sampled=sampled,
                missing=[op for op, names in paths.items() if not names],
                low_overlap=[n for n, c in cases.items() if c['owners'] > 1 and c['overlap_ratio'] < .2])


def rolling_summary(cases):
    case = cases['rolling']
    sweeps = {name: c['sweeps'] for name, c in cases.items() if 'sweeps' in c}
    counts = ', '.join(f"{name} {e['overlaps']}/6" for name, e in sweeps.items())
    return (f"Rolling fairness: {case['overlapping_releases']}/{case['paired_releases']} release pairs overlapped. "
            f"Replacement visits with a waiting peer (write A/B, read A/B): {case['shared_service']}. "
            f"Sweeps with overlapping reader and writer visits: {counts}. "
            f"Slower writer A: {sweeps['asymmetric']['slower_writer']}/5 after startup. "
            f"Full-port retries: {sweeps['full_ports']['retries']}. "
            f"Shutdown: {sweeps['loaded_shutdown']['after_close']} dispatched after closure, "
            f"{sweeps['loaded_shutdown']['persisted']} total writes verified after reopen.")


def write_results(spec, output, report):
    findings = json.loads((spec / 'findings.json').read_text())
    findings['workflow_complete'] = False
    lines = ['# '+findings['system'], '', 'Source tree: `'+report['tree']+'`.', '']
    if 'odin_mutations' not in report:
        lines.append('Incomplete. Inspect summary.json and the last TLC log. Repeat validation and hunting before drawing conclusions.')
    else:
        coverage = report['coverage']
        hunt = report['hunt']
        gaps = coverage['missing']
        low = coverage['low_overlap']
        if spec.parent.name == 'sqlite_crash':
            duplicates = [name for name, case in report['cases'].items() if 'invariant' in case['at_most_once']]
            if duplicates != ['legacy_commit']:
                raise RuntimeError(f'Review changed retry behavior before reporting: {duplicates}')
            title = 'Legacy control: retry without an operation ID creates a second task'
            summary = ('The first task survives in the WAL before the worker receives its completion. '
                       'The executor request ID does not identify a durable operation. Repeating the same '
                       'Create_Task allocates ID 2 and writes a second history event. This violates the '
                       'at-most-once hypothesis, not SQLite atomicity.')
            affected = ['workspace_db/task_create.odin:78', 'workspace_db/executor_linux.odin:916',
                        'workspace_db/executor_linux.odin:932', 'worker_db.odin:63']
            evidence = output/'spec/output'
            evidence.mkdir(parents=True, exist_ok=True)
            for name in duplicates:
                shutil.copyfile(output/f'Once_{name}.log', evidence/f'Once_{name}.log')
                shutil.copyfile(output/f'Once_{name}.cfg', output/f'spec/Once_{name}.cfg')
            findings['findings'].append(dict(id='MC-1', title=title, source='model-checking',
                scenario=', '.join(duplicates), invariant='AtMostOnce', config='Once_legacy_commit.cfg',
                counterexample='spec/output/Once_legacy_commit.log', affected_code=affected, summary=summary))
            lines += ['All seven keyed histories ended with one task, one history entry and one receipt.', '',
                      '## Bug 1: '+title, '', summary, '', 'Reproduced in: '+', '.join(duplicates)+'.',
                      'Affected code: '+', '.join(affected)+'.',
                      'The test also retries after worker receipt. It does not exercise network delivery or power loss.',
                      '', '## Bounded checks', '']
        else:
            lines += ['No violation in the bounded checks. Counterexamples from reachability and mutation controls are expected.', '']
        lines += [
                  f"The accepted `{hunt['case']}` replay reached `{hunt['trigger']}`. Independent BFS reached it in {hunt['premise']['witness_steps']} steps.", '',
                  '| Exhausted BFS | Distinct states | Depth |', '|---|---:|---:|']
        if 'exploration' in report:
            runs = {'shared model': report['exploration']}
            if 'pairs' in report:
                runs['one writer and one reader'] = report['pairs']['exploration']
        else:
            runs = {case: result['exploration'] for case, result in report['cases'].items() if 'exploration' in result}
        if 'ordinary' in report:
            runs['ordinary (model only)'] = report['ordinary']
        for kind in ('safety', 'liveness'):
            if kind in hunt:
                runs['hunt: '+kind] = hunt[kind]
        for name, run in runs.items():
            lines.append(f"| {name} | {run['distinct']} | {run['depth']} |")
        lines += ['', 'See [accepted actions and intervals](trace-coverage.md).']
        if 'contention' in report:
            race = report['contention']
            lines.append(f"Focused intervals overlapped in {race['overlapping']}/{race['attempts']} paired starts. "
                         'The full-trace ratios include all cross-thread combinations.')
        if 'rolling' in report.get('cases', {}):
            lines.append(rolling_summary(report['cases']))
        if 'rollback_concurrency' in report:
            race = report['rollback_concurrency']
            lines.append(f"Failed COMMIT overlapped the first reader step in {race['overlapping']}/{race['attempts']} synchronized starts. "
                         'The full-trace denominator also includes the worker and all other calls. '
                         'BFS checks reference orderings. The fixture checks connection reuse, sequence and byte accounting.')
        if 'transactions' in report:
            lines.append('The [transaction replay](transactions/bug-report.md) checks the two ungated runs, the retention control, 256 four-job rounds and 128 synchronized pairs.')
        if 'windows' in report:
            p = report['pairs']
            lines += ['', f"Synchronized pairs: {len(p['races'])}/{p['trials']} COMMIT/first-step intervals overlapped ({p['overlap_ratio']:.2%}). "
                      f"Observed orders among overlaps: {dict(p['outcomes'])}. Pair target (20% and both orders): {'met' if p['target_met'] else 'missed'}.",
                      f"Across all {p['full_trace']['cross_thread_pairs']} cross-lane combinations, including different rounds, the same overlaps account for {coverage['boundary_ratios']['pairs']:.3%}. "
                      'The rendezvous precedes both timed SQLite calls. Outer calls include waiting and do not measure pair concurrency.']
            w = report['windows']
            full = w['full_trace']
            lines += ['', f"Across {w['trials']} rounds, {w['overlapping_trials']} had competing calls. "
                      f"{len(w['races'])}/{w['cross_thread_pairs']} within-round COMMIT/step pairs overlapped. "
                      f"Serialization by observed IDs: {dict(w['outcomes'])}. Writer orders: {dict(w['writer_orders'])}.",
                      f"Across the entire batch, {full['overlaps']}/{full['cross_thread_pairs']} execute_job pairs overlapped ({full['overlap_ratio']:.2%}).",
                      f"Synthetic round {w['alternate_trial']}: changing both observations reversed only the competing pair. Changing just the second failed replay search."]
            if coverage['below_boundary_target']:
                lines.append('Below 20% boundary overlap: '+', '.join(coverage['below_boundary_target'])+'. The drain prevents cross-round overlap.')
            with (output/'trace-coverage.md').open('a') as ledger:
                ledger.write('\nPositive-duration COMMIT/first-step overlap across all cross-lane pairs (excluding endpoint ties):\n\n')
                for name, ratio in coverage['boundary_ratios'].items():
                    ledger.write(f'- {name}: {ratio:.5%}\n')
        if coverage.get('no_window_overlap'):
            lines.append('No competing commit/snapshot windows: '+', '.join(coverage['no_window_overlap'])+'. Overlapping calls do not imply ambiguous serialization.')
        if gaps:
            lines.append('Missing actions: '+', '.join(gaps)+'. Collect those paths before claiming coverage.')
        if low:
            lines.append('Below 20% cross-thread overlap: '+', '.join(low)+'. These traces fall short of the concurrency target.')
        lines.append('Review the code-to-action mapping and field provenance before counting real coverage. The automated audit measures accepted events and matcher sensitivity only.')
    (output / 'findings.json').write_text(json.dumps(findings, indent=2)+'\n')
    (output / 'bug-report.md').write_text('\n'.join(lines)+'\n')
