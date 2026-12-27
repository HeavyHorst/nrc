"""Reviewed guarantees for executor campaigns and maintenance pages."""
import re

from model_coverage import inventory
from model_hunts import ACTION_CHECKS, CAMPAIGNS, EXECUTOR_FAULTS, TEMPORAL_CHECKS
from property_delta import configuration


EXECUTOR = 'workspace_db/executor_linux.odin'
# Guarantee, production anchor, model action, observed field(s). The mode and
# fault come from the actual controls, so the index cannot name a stale mutant.
ORDER = {
    'ExecutionFIFO': ('A dependent job starts after its predecessor finishes execution.',
                      'return job.sequence == finished + 1', 'Take', 'take.sequence, store.key'),
    'ResponseFIFO': ('Job 2 cannot be delivered before job 1 on the same connection.',
                     'if job.sequence == job.order.received + 1 && !(job.lane == 0 && writer_blocked) {',
                     'Receive', 'receive.job, receive.sequence'),
    'WriterOrder': ('A skipped writer blocks later writer deliveries in that scan.',
                    'if job.lane == 0 do writer_blocked = true\n\t\tprevious = job', 'Receive', 'take.job, receive.job'),
    'WriterHold': ('A held writer spool excludes the next writer.',
                   'if lane == 0 && port.streaming != 0 do continue\n\t\t\tjob := take_lane_job(port)',
                   'Take', 'release.more, finish.job, take.job'),
    'CreditBalance': ('Intermediate chunks retain their job credit.',
                      'port.in_flight -= 1', 'Release', 'release.credits, release.more'),
    'Terminal': ('A failed second spool read terminates delivery with a failure.',
                 'job.result.delivery_failed = true', 'Publish', 'publish.failed, publish.more'),
    'CanRetry': ('An empty, blocked scan still permits a lane step in this fixture.',
                 'job := take_lane_job(port)\n\t\t\tif job == nil do continue', 'Miss', 'empty.job, miss, take.job'),
}

PAGES = {
    'Atomic': ('The first page and both graphs share a commit.', EXECUTOR,
               'commit(store, first.request.shard, count)', 'Commit', 'graphs and stale rows after restart', 'lost'),
    'Budget': ('Each timer tick permits eight admissions.', 'worker_db.odin',
               'MONITOR_MAINTENANCE_JOBS_PER_TICK :: 8', 'Scan', 'tick, budget and jobs', 'extra'),
    'RotationBound': ('Three busy shards get one turn each per round.', 'worker_db.odin',
                      'state.monitor_shard = (shard + 1)', 'Scan', 'page shard across tick boundary', 'tick_reset'),
    'Reset': ('Restart does not inherit a callback cursor.', 'worker_db.odin',
              'state.monitor_cursors[job.request.shard] =', 'Kill', 'first input cursor after restart', 'resume'),
    'Exact': ('Retries preserve both graphs and drain the last page.', 'sqlite_operations.odin',
              'db.lookup_operation(store, &key, buffer[:])', 'Reply', 'receipt, graph and stale totals', 'repeat'),
}


def contracts(root, campaign, cases):
    def locate(file, anchor):
        text = (root/file).read_text()
        if text.count(anchor) != 1:
            raise ValueError(f'property source needs review: {file}: {anchor}')
        line = text.count('\n', 0, text.index(anchor) + int(anchor.startswith('\n'))) + 1
        return f'{file}:{line}'

    base = f'test/model_check/{campaign}/'
    brief = base+'modeling-brief.md'
    if not (root/brief).is_file():
        raise ValueError(f'missing source: {brief}')
    spec = base+'spec/'
    module, rules = ('Maintenance', PAGES) if campaign == 'maintenance' else ('MC', ORDER)
    operators, _, declared = configuration(root/spec/(module+'.cfg'))
    if campaign in CAMPAIGNS:
        rules = CAMPAIGNS[campaign].RULES
        faults = CAMPAIGNS[campaign].FAULTS
        properties = set(operators.get('PROPERTIES', []))
        if (declared | properties != rules.keys() or properties != rules.keys() & (ACTION_CHECKS | TEMPORAL_CHECKS)
                or len(faults) != len(rules) or {f[-1] for f in faults} != rules.keys()):
            raise ValueError(f'{campaign} checks, sources and controls disagree')
        result = {}
        observed = inventory(campaign)
        for mode, target, old, new, name in faults:
            rule, file, anchor, action, fields = rules[name]
            if target != 'base' or old == new or not 0 <= mode < len(cases):
                raise ValueError(f'{campaign}/{name}: expected a transition control in a known case')
            # Job identity is checked by dispatch, not by field sensitivity.
            for op, field in re.findall(r'\b(\w+)\.(\w+)', fields):
                if op not in observed or (field != 'job' and field not in observed[op]):
                    raise ValueError(f'{campaign}/{name}: untracked observation {op}.{field}')
            result[name] = dict(guarantee=rule, implementation=locate(file, anchor),
                                property=locate(spec+'MC.tla', '\n'+name+' =='),
                                action=locate(spec+'base.tla', action), source=brief, observation=fields,
                                case=cases[mode], control=dict(site=locate(spec+target+'.tla', old),
                                                              replace=old, with_value=new),
                                limit=CAMPAIGNS[campaign].__doc__)
        return result
    if declared != rules.keys():
        raise ValueError(f'{module} invariant and source inventories disagree')
    if campaign == 'maintenance':
        pages = spec+'Maintenance.tla'
        result = {name: dict(guarantee=rule, implementation=locate(file, anchor),
                             property=locate(pages, name+' =='), action=locate(pages, action+' =='),
                             source=brief, observation=fields, control=control,
                             limit='Four finite scenarios with process kills, not power loss.')
                  for name, (rule, file, anchor, action, fields, control) in PAGES.items()}
        spec = base+'spec/Admission.tla'
        return result | {name: dict(guarantee='Admit a refused timer on the first final writer release before refill.',
                           implementation=locate(file, anchor), property=locate(spec, 'Progress =='),
                           action=locate(spec, action+' =='), observation='worker occupancy and pending maintenance',
                           source=brief, control=name,
                           limit='Completing writers, due timer, available tick budget. Byte pressure uses a reduced budget.')
                for name, file, anchor, action in [
                    ('saturation', 'worker_db.odin', 'if retry do worker_db_submit_monitor_maintenance()', 'Drain'),
                    ('byte_saturation', EXECUTOR, 'request.operation == .Command) && !take_credit', 'Tick')]}
    if {f[-1] for f in EXECUTOR_FAULTS} != ORDER.keys():
        raise ValueError('executor invariant, source and control inventories disagree')
    result = {}
    for mode, _, old, new, name in EXECUTOR_FAULTS:
        rule, anchor, action, fields = ORDER[name]
        result[name] = dict(guarantee=rule, implementation=locate(EXECUTOR, anchor),
                            property=locate(spec+'MC.tla', name+' =='),
                            action=locate(spec+'base.tla', action+(' ==' if action == 'Miss' else '(j) ==')),
                            source=brief, observation=fields, case=cases[mode],
                            control=dict(replace=old, with_value=new),
                            limit='One port, four jobs. Enabledness does not imply eventual scheduling.')
    return result
