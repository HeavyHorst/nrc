"""Incremental checks for the one-port Pressure scenario, not all maintenance."""
import json
import shutil
import subprocess

from model_hunts import bfs
from run_mutation_audit import mutate


SPEC = 'test/model_check/maintenance/spec/'
WORKER = 'worker_db.odin'
EXECUTOR = 'workspace_db/executor_linux.odin'
CALLER = 'worker.odin'
FIXTURE = 'test/e2e/maintenance_load_test.go'
PROBE = 'test/maintenance_load.py'
REFERENCE = SPEC + 'Pressure.tla'
VIEWS = {'Full': ('Next', 'INVARIANTS FirstRelease PageOrder'),
         'Focus': ('FocusNext', 'INVARIANT FirstRelease'),
         'Open': ('OpenNext', 'INVARIANTS FirstRelease PageOrder'),
         'Discharge': ('Next', 'PROPERTY Discharge')}
UPDATE_FILES = ['Update.tla', *(f'Update{view}.cfg' for view in VIEWS)]

# Reviewed blobs, not a keyword heuristic. The second executor revision
# (7b270184) removes a frame charge; neither charge exhausts the byte budget
# in the 48-small-writer fixture. Admission's byte campaign is NOT excluded.
BEFORE = '37b1b60877671d4a883be20c656ee56245f300a1'
FIX = 'd4d85608fa34395d4b4040529ae5aee5ab929f58'
OLD_WORKER = '5b9ebdd97a9fb166f9b19f7afb764b6cb265f34b'
RETRY_WORKER = 'b417200e1cfd79b6f242570d34d5d4fb01f22539'
TIMER = '5649424fcc1dfdd4bb2190d0faa08c03dcdff6a2'
OLD_EXECUTOR = '3fb25ad02f38e714a4efa0183afbf6b75d7f8928'
RETRY_FIXTURE = '1deb29945a1c1dd55edd9b1b8eb31d57ef87a8b5'
# The Go schedule and Python instrumentation must match the implementation.
# Do not accept an arbitrary combination of individually recognized blobs.
SOURCES = (WORKER, EXECUTOR, CALLER, FIXTURE, PROBE)
ORIGINAL = (OLD_WORKER, OLD_EXECUTOR, TIMER, '8a449b9b51d010acfd56e393a5ac7711567c3ba9',
            'e54c6bc9f7439397ebf5ec4fa27729f5322332af')
SLOTS = (RETRY_WORKER, OLD_EXECUTOR, TIMER, RETRY_FIXTURE, '81d566b692a5cb5bf1a3ea7f43ff8f0f67a1cc41')
BYTES = (RETRY_WORKER, '1b7a231a903e20435ef12ceee223f1ea8516a150', TIMER, RETRY_FIXTURE,
         '433451e5e791200104c11e930a8bfeefe6d0b6f1')
# The same gates and workload now record worker credits and the final DB read.
READINGS = (*BYTES[:3], 'fbd3eede8d60e1974e44b69dc93559511857f7c7', 'b8fa81edda245952031ef302c96c00272ee876cc')
# The worker ledger samples each charge and release without adding a scheduling gate.
LEDGER = (*BYTES[:3], 'ffffd4080516b3e9003a483e68c702aa2503bff4', 'c2fed63da3838f474f5f88298825cdf5667a0abd')
OLD_PRESSURE = '52b8a050040f01d7e06a4548df614e98896b6f49'
PRESSURE = 'bc0811c433877fbce7b9159d265034f8f9835016'


def inputs(git, tree):
    rows = git('ls-tree', tree, '--', *SOURCES, REFERENCE, *(SPEC + f for f in UPDATE_FILES))
    return {path: meta.split()[-1] for meta, path in (line.split('\t') for line in rows.splitlines())}


def decision(old, new):
    """Only decide a reviewed projection. Unknown transitions require review."""
    before, after = (tuple(tree.get(path) for path in SOURCES) for tree in (old, new))
    if (before not in {ORIGINAL, SLOTS, BYTES, READINGS, LEDGER} or after not in {SLOTS, BYTES, READINGS, LEDGER}
            or old.get(REFERENCE) not in {OLD_PRESSURE, PRESSURE} or new.get(REFERENCE) != PRESSURE):
        return dict(disposition='REVIEW_REQUIRED', reason='unrecognized Pressure source/reference transition',
                    repair=None)
    changed = old[WORKER] != new[WORKER]
    if changed:
        reason = 'd4d85608: retry before the next completion, not after the group and socket refill'
    elif old[EXECUTOR] != new[EXECUTOR]:
        reason = '48 small writes saturate slots, not bytes; either frame charge fits after release'
    elif before != after:
        reason = 'credit and snapshot probes preserve the Pressure admission and release schedule'
    else:
        reason = 'worker, executor, caller and fixture blobs identical at the Pressure boundary'
    repair = not changed and old[REFERENCE] != new[REFERENCE]
    return dict(disposition='MODEL_CHANGE_REQUIRED' if changed else 'NO_MODEL_CHANGE', reason=reason,
                repair='replace stale two-refusal reference for already retrying worker' if repair else None)


def events(folder, name):
    trace = json.loads((folder / (name + '.log.trace.json')).read_text())['counterexample']
    states, edges = trace['state'], trace['action']
    if (not edges or len(states) != len(edges)+1
            or any(a != states[i] or b != states[i+1] for i, (a, _, b) in enumerate(edges))):
        raise ValueError(f'disconnected Pressure witness: {name}')
    return [state['s']['event'] for _, state in states[1:]]


def coverage(full, focus, opened, late, strict, wrong_page):
    # The concrete replay records every client. Open BFS can jump over the
    # first refill burst, but must retain its endpoint and all completions.
    retry = [[2, 48, 48], [4, 1, 32, 0], [5, 1, 0], [3, 49, 48], [5, 2, 1]]
    if (full[48:53] != retry or full[-1] != [6, 49, 31] or focus != full[:53]
            or late != full[:51] + [[5, 2, 1]]):
        raise ValueError('missing first-release interaction or late-retry control')
    start = full.index([5, 32, 31]) + 1
    stop = full.index([1, 80, 48])
    if opened != full[:start] + full[stop:] or opened[start+1] != [4, 33, 32, 17]:
        raise ValueError('open witness missed burst or page dispatch')
    if strict != full[:start+1] or strict[-1] != [1, 50, 18]:
        raise ValueError('strict environment missed first refill')
    if wrong_page != full[:stop+1] + [[4, 33, 32, 18]]:
        raise ValueError('wrong page position missed second dispatch')
    return dict(release=1, retry_position=49, refill=stop-start+1, page_group_position=17)


def check_views(runner, folder):
    """Run on copies in a fresh evidence directory; never mutate the baseline."""
    module = folder/'Update.tla'
    checks = {}
    for view, (step, properties) in VIEWS.items():
        cfg = (folder/f'Update{view}.cfg').read_text()
        if cfg.split() != f'INIT Init NEXT {step} {properties}'.split():
            raise ValueError(f'incomplete Update{view} contract')
        checks[view] = bfs(runner, module, cfg, folder, view)
    for view in ('Full', 'Focus', 'Open'):
        inv = 'MissingRetry' if view == 'Focus' else 'MissingPage'
        cfg = f'INIT Init\nNEXT {VIEWS[view][0]}\nINVARIANT {inv}\n'
        name = view + 'Reach'
        checks[name] = bfs(runner, module, cfg, folder, name, inv)

    # Remove all refill effects from the rely, not from the real transition
    # relation. Discharge must fail at the first client after the first group.
    strict = (folder/'UpdateDischarge.cfg').read_text() + '\nCONSTANT EnvUpdate <- Drain\n'
    checks['strict'] = bfs(runner, module, strict, folder, 'strict', 'Discharge')
    source = (folder/'Pressure.tla').read_text()
    for name, inv, old, new in [
        ('late', 'FirstRelease', r's.collected<s.sent /\ ~Retry', 's.collected<s.sent'),
        ('wrong_page', 'PageOrder', 'THEN 49-s.sent', 'THEN 50-s.sent'),
    ]:
        mutant = folder/name
        mutant.mkdir()
        shutil.copyfile(module, mutant/module.name)
        (mutant/'Pressure.tla').write_text(mutate(source, dict(name=name, old=old, new=new)))
        checks[name] = bfs(runner, mutant/module.name, f'INIT Init\nNEXT Next\nINVARIANT {inv}\n', folder, name, inv)
    names = ('FullReach', 'FocusReach', 'OpenReach', 'late', 'strict', 'wrong_page')
    checks['coverage'] = coverage(*(events(folder, name) for name in names))
    return checks


def run(root, dest, data):
    """Call after maintenance validation and confirm_admission on this snapshot."""
    old, new = data['pressure_inputs']
    result = dict(scope='Pressure', before=old, after=new, **decision(old, new))
    trace = json.loads((dest/'pressure.json').read_text())
    if (len(trace) != 230 or trace[50:53] != [[5, 1, 0], [3, 49, 48], [5, 2, 1]]
            or trace[-1] != [7, 111, 0]):
        raise ValueError('missing fresh Pressure retry trace')
    result['trace'] = 'pressure.json'
    # The parent always checks ordinary Pressure MC, trace and controls anew,
    # including for reference-only repairs. A new/edited checking view or a
    # weekly regression also exercises the historical change, separately from
    # the actual source disposition. No new Update is generated for a repair.
    if not (result['disposition'] != 'NO_MODEL_CHANGE' or data['requested_profile'] == 'weekly'
            or any(old.get(SPEC+f) != new.get(SPEC+f) for f in UPDATE_FILES)):
        return result
    folder = dest.resolve()/'incremental'
    folder.mkdir()
    for name in ['Pressure.tla', *UPDATE_FILES]:
        shutil.copyfile(root/SPEC/name, folder/name)
        digest = subprocess.check_output(['git', 'hash-object', '--no-filters', folder/name], cwd=root, text=True)
        if digest.strip() != new.get(SPEC+name):
            raise ValueError(f'Pressure input changed since snapshot: {name}')
    runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=root, text=True).strip()
    result['history'] = dict(before=BEFORE, after=FIX)
    result['checks'] = check_views(runner, folder)
    witness = events(folder, 'FullReach')
    if witness != trace[:len(witness)]:
        raise ValueError('Pressure update witness differs from fresh replay')
    return result
