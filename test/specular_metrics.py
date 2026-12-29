"""Read Specular campaign summaries without interpreting missing checks as passes."""


def metrics(report: dict) -> dict:
    """Count reported baseline histories, replay witness steps (executor: logged actions),
    and distinct states summed per exhausted positive search, not a graph union.
    Mutations are recorded controls, not a kill rate or an estimate of survivors.
    Negative counts exclude mutation controls. Overlap pools baseline cross-thread
    pairs, not SQLite projections, synchronized trials or internal SQL windows.
    """
    totals = dict.fromkeys(('histories', 'steps', 'states', 'mutations', 'negative'))
    warnings = []
    overlaps = pairs = 0

    def add(key, count):
        if type(count) is int and count >= 0:
            totals[key] = (totals[key] or 0) + count

    def search(run):
        if isinstance(run, dict) and run.get('exhausted') is True:
            add('states', run.get('distinct'))

    def actions(trace):
        for count in trace.get('actions', {}).values():
            add('steps', count)

    def visit(block, path='', projected=False):
        nonlocal overlaps, pairs
        for message in block.get('warnings', []):
            warnings.append(path + message)
        if block.get('status') not in (None, 'passed'):
            warnings.append(f"{path}status: {block['status']}; counts may be partial")
        if 'models' in block:
            if block.get('intervals'):
                warnings.append(path + 'Simulated baseline; real intervals cover selected calls only.')
            elif any(model.get('linux') for model in block['models'].values()):
                warnings.append(path + 'Simulated baseline with selected Linux traces; no liveness proof.')
            else:
                warnings.append(path + 'Simulation only: no real trace coverage or liveness proof.')
            for name, model in block['models'].items():
                visit(model, path + name + '.')
        if isinstance(block.get('scope'), str):
            warnings.append(path + block['scope'])

        # A single replay can batch many histories. Only use a reported count.
        cases = block.get('cases')
        histories = block.get('histories', block.get('validated'))
        if type(cases) is int:  # multi-client mixed schedules
            histories = cases
        add('histories', histories)
        if isinstance(block.get('replay'), dict):
            add('steps', block['replay'].get('witness_steps'))
        for replay in block.get('replays', {}).values():
            # Multi-tab and multi-client put rejected traces in this same map.
            if replay.get('exhausted') is True:
                add('negative', 1)
            elif 'witness_steps' in replay:
                if histories is None:
                    add('histories', 1)
                add('steps', replay['witness_steps'])

        for key in ('negative', 'trace_negatives', 'snapshot_controls'):
            if key in block:
                # These negative replays use rebuilt servers, not edited traces.
                fault = {'monitoring': 'receipt', 'retained': 'rebroadcast2'}.get(block.get('campaign'))
                rebuilt = key == 'negative' and fault in block[key]
                if rebuilt:
                    add('mutations', 1)
                add('negative', len(block[key]) - int(rebuilt))
        for key in ('rejected_trace', 'body_only', 'swapped_callbacks', 'resurrected',
                    'wrongPeer', 'wrongCallback', 'wrongDatabase', 'reversedMoves', 'lostLaterMove'):
            if block.get(key):
                add('negative', 1)
        for key in ('mutants', 'model_mutations', 'odin_mutations', 'replayed',
                    'implementation_mutants', 'implementation', 'client_mutants'):
            if key in block:
                add('mutations', len(block[key]))
        for key in ('implementation_mutant', 'client_mutant', 'mixed_client_mutant',
                    'client_control', 'wrong_id', 'server_mutant_cases'):
            if block.get(key):  # One server mutant exercised by several schedules.
                add('mutations', 1)

        # Whitelist search roles. Negative replays also report exhausted BFS.
        for key in ('model', 'hunt', 'ordinary', 'exploration', 'mixed'):
            search(block.get(key))
        for key in ('safety', 'liveness'):
            search(block.get('hunt', {}).get(key))
        if 'progress' in block and isinstance(block['progress'], dict):
            for run in block['progress'].get('fair', []):
                search(run)
            if block['progress'].get('starvation', {}).get('cycle') == 'Progress':
                add('mutations', 1)
        if block.get('deep_simulation', {}).get('negative_control', {}).get('invariant') == 'Balance':
            add('mutations', 1)
        if 'executor_replay' in block:
            add('mutations', len(block['executor_replay']))
        if 'cyclic' in block:
            search(block['cyclic']['fair'])
            if block['cyclic']['starvation']['cycle'] == 'Progress':
                add('mutations', 1)
        if 'worker_plan' in block:
            add('negative', 1 if 'worker' in block['worker_plan'] else len(block['worker_plan']))
        for key in ('stages', 'search'):
            runs = block.get(key, {})
            if 'distinct' in runs:
                search(runs)
            else:
                for run in runs.values():
                    search(run)

        coverage = block.get('coverage', {})
        for key in ('missing', 'low_overlap', 'below_boundary_target', 'no_window_overlap'):
            if coverage.get(key):
                warnings.append(f"{path}{key}: {', '.join(coverage[key])}")
        if block.get('transaction_concurrency') == 'insufficient':
            warnings.append(path + 'Insufficient transaction concurrency.')
        race = block.get('rollback_concurrency', {})
        if race.get('full_trace_target_met') is False:
            warnings.append(f"{path}Full-trace overlap target missed; failed COMMIT overlapped "
                            f"the first read in {race['overlapping']}/{race['attempts']} starts.")

        if isinstance(cases, dict):
            if 'transactions' in block:
                warnings.append(path + 'Executor overlap measures full calls, not SQL windows or synchronized trials.')
            for name, case in cases.items():
                search(case.get('exploration'))
                search(case.get('at_most_once'))
                if case.get('at_most_once', {}).get('invariant') == 'AtMostOnce':
                    warnings.append(f'{path}{name}: retry violated AtMostOnce; not an atomicity failure.')
                if not case.get('replay') or projected:
                    continue  # Transaction cases project these same executor logs.
                add('histories', 1)
                actions(case)
                if name.startswith('contended_') or name == 'rolling' or 'sweeps' in case:
                    continue  # Synchronized starts have a separate denominator.
                if case.get('cross_thread_pairs') and 'overlaps' in case:
                    pairs += case['cross_thread_pairs']
                    overlaps += case['overlaps']
                    if case['overlaps'] < .2 * case['cross_thread_pairs'] and name not in coverage.get('low_overlap', []):
                        warnings.append(f"{path}{name}: low overlap ({case['overlaps']}/{case['cross_thread_pairs']}).")
        for key in ('windows', 'pairs', 'contended', 'two_waves'):
            batch = block.get(key, {})
            search(batch.get('exploration'))
            if batch.get('replay'):
                add('histories', batch.get('trials'))
                actions(batch.get('full_trace', {}))
                if ('schedule' in batch and 'races' in batch and 'cross_thread_pairs' in batch
                        and 'cross_thread_pairs' in batch.get('full_trace', {})):
                    warnings.append(f"{path}{key} ({batch['schedule']}): {len(batch['races'])}/"
                                    f"{batch['cross_thread_pairs']} within-round COMMIT/first-step pairs overlapped; "
                                    f"{batch['full_trace']['cross_thread_pairs']} pairs including different rounds.")
            if key == 'two_waves' and key in block and batch.get('target_met') is not True:
                warnings.append(f'{path}{key}: missing or missed 20% within-round and per-wave targets with both orders.')
            elif batch.get('target_met') is False:
                warnings.append(f'{path}{key}: synchronized pair target missed (20% overlap and both orders).')

        # CLI, proxy and backup families share a schema but not a fixed name list.
        for name, child in block.items():
            if not isinstance(child, dict):
                continue
            if name in ('transactions', 'mixed') or type(child.get('histories')) is int:
                visit(child, path + name + '.', projected=name == 'transactions')

    visit(report)
    return dict(**totals, overlap=overlaps / pairs if pairs else None, warnings=warnings)
