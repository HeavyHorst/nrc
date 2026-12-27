"""Compare named obligations over two bounded TLC graphs.

Each graph is explored separately: never alternate old and new actions. Both
predicates see the very same state via named INSTANCEs, including their own
helpers. A witness is a counterexample to one direction of implication, not a
failure of either original model check. Absence requires an exhausted BFS.
TLC checks action implications on edges, temporal implications on behaviors
of each configured spec, and fairness implications on each graph *without*
fairness assumptions. No conclusion here compares the graphs themselves.
"""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
NAME = r'[A-Za-z_][A-Za-z_0-9]*'
STANDARD = {'Naturals', 'Integers', 'Sequences', 'FiniteSets', 'Bags'}
DIRECTIVES = set('''INIT NEXT SPECIFICATION CONSTANT CONSTANTS INVARIANT INVARIANTS PROPERTY PROPERTIES
                    CONSTRAINT CONSTRAINTS ACTION_CONSTRAINT ACTION_CONSTRAINTS SYMMETRY VIEW ALIAS
                    POSTCONDITION CHECK_DEADLOCK TYPE TYPE_CONSTRAINT PERIODIC'''.split())


class Unsupported(Exception):
    pass


def configuration(path):
    operators, constants, invariants = {}, {}, set()
    properties = set()
    for raw in path.read_text().splitlines():
        line = raw.partition(r'\*')[0].strip()
        if not line:
            continue
        # TLC also accepts adjacent directives on one line. Never swallow a
        # graph constraint as part of a list of unchecked property names.
        if DIRECTIVES.intersection(line.split()[1:]):
            raise Unsupported(f'Expected one directive per line in {path}: {line}')
        if match := re.fullmatch(fr'(INIT|NEXT|SPECIFICATION)\s+({NAME})', line):
            if match[1] in operators:
                raise Unsupported(f'Duplicate {match[1]} in {path}')
            operators[match[1]] = match[2]
        elif match := re.fullmatch(fr'CONSTANTS?\s+({NAME})\s*=\s*(\d+|TRUE|FALSE|"[\w.-]*")', line):
            if match[1] in constants:
                raise Unsupported(f'Duplicate constant in {path}: {line}')
            constants[match[1]] = match[2]
        elif re.fullmatch(fr'(INVARIANTS?|PROPERTY|PROPERTIES)(?:\s+{NAME})+', line):
            kind, *names = line.split()
            target = invariants if kind.startswith('INV') else properties
            for name in names:
                if name in invariants or name in properties:
                    raise Unsupported(f'Duplicate check in {path}: {name}')
                target.add(name)
        else:
            raise Unsupported(f'Unsupported config directive in {path}: {line}')
    if operators.keys() not in ({'INIT', 'NEXT'}, {'SPECIFICATION'}):
        raise Unsupported(f'Expected either INIT and NEXT or SPECIFICATION in {path}')
    if properties:
        operators['PROPERTIES'] = sorted(properties)
    return operators, constants, invariants


def stage(folder, module, prefix, work):
    # Rewrite only module headers and local import edges. Leave operator
    # binding, substitution, level checking and evaluation entirely to TLC.
    variables, staged = set(), set()

    def copy(name, *, scoped=False):
        if name in staged:
            if name == 'Budget':
                raise Unsupported('Repeated or mixed Budget import')
            return prefix + name
        path = folder / (name + '.tla')
        if name in STANDARD and not path.exists():
            return name
        staged.add(name)
        source = path.read_text()
        code = re.sub(r'\\\*[^\n]*', '', source)
        if '(*' in code or len(re.findall(r'\bMODULE\b', code)) != 1:
            raise Unsupported(f'Expected flat modules: {path}')
        if re.search(r'\bINSTANCE\b', code):
            # event_loop materializes Budget locally. Its state is bound to
            # Match!d, not an extra free variable in the comparison graph.
            binding = 'B == INSTANCE Budget WITH Mode <- Workload, s <- d'
            if (name != 'Match' or len(re.findall(r'\bINSTANCE\b', code)) != 1 or
                    not re.search(fr'(?m)^{re.escape(binding)}$\s*(?=^{NAME}\s*==|^={{4,}})', code)):
                raise Unsupported(f'Unsupported INSTANCE in {path}')
            source = source.replace(binding, binding.replace('Budget', copy('Budget', scoped=True)))
        header = re.match(fr'\s*-{{4,}}\s+MODULE\s+({re.escape(name)})\s+-{{4,}}', source)
        if not header:
            raise Unsupported(f'Unexpected module header: {path}')
        source = source[:header.start(1)] + prefix + source[header.start(1):]
        if not scoped:
            for decl in re.finditer(fr'(?m)^\s*VARIABLES?\s+({NAME}(?:\s*,\s*{NAME})*)\s*$', code):
                variables.update(re.findall(NAME, decl[1]))
        if re.search(r'\bEXTENDS\b', code):
            extends = re.search(fr'(?m)^[ \t]*EXTENDS[ \t]+({NAME}(?:[ \t]*,[ \t]*{NAME})*)[ \t]*(?:\\\*.*)?$', source)
            if not extends:
                raise Unsupported(f'Expected single-line EXTENDS in {path}')
            imports = [copy(dep, scoped=scoped) for dep in re.findall(NAME, extends[1])]
            source = source[:extends.start(1)] + ', '.join(imports) + source[extends.end(1):]
        (work / (prefix + name + '.tla')).write_text(source)
        return prefix + name

    copy(module)
    return variables


def temporal_formula(body):
    # TLC cannot expand temporal IF beneath implication. Lower only the
    # campaigns' flat guards, keeping quantifiers and helper names in scope.
    guard = fr'(?:{NAME}(?: = \d+)?)'
    match = re.fullmatch(fr'(\\A {NAME} \\in {NAME}\s*:\s*)?IF ({guard}) THEN (.+?)\s+ELSE (.+)', body, re.S)
    if not match:
        return body
    prefix, condition, yes, no = match.groups()
    if re.search(r'\b(?:IF|ELSE)\b|"', yes) or '"' in no:
        raise Unsupported(f'Unsupported nested temporal condition: {body}')
    return (prefix or '') + fr'((({condition}) => ({yes})) /\ (~({condition}) => ({temporal_formula(no)})))'


def obligations(path, spec, common):
    # Only split the flat, column-zero definitions used by the campaigns.
    # Put derived operators *inside* their own module so helper bindings,
    # including the subscript of a stuttering action, stay revision-local.
    source = path.read_text()
    code = re.sub(r'\\\*[^\n]*', '', source)
    extra, actions, temporal = [], [], []

    def definition(name, params=''):
        boundary = fr'(?=^{NAME}(?:\([^\n]*?\))?[ \t]*==|^={{4,}})'
        match = re.search(fr'(?ms)^{name}{params}[ \t]*==\s*(.*?){boundary}', code)
        if not match:
            raise Unsupported(f'Expected direct definition of {name} in {path.name}')
        return match[1].rstrip(), match.start(1) - code.rfind('\n', 0, match.start(1)) - 1

    for name in common:
        body, column = definition(name)
        tokens = re.sub(r'"(?:\\.|[^"\\])*"', '', body)
        if (re.fullmatch(fr'\[\]\s*\[.+\]_({NAME}|<<[\w, ]+>>)', body, re.S)
                and len(re.findall(r'\[\]\s*\[', tokens)) == 1):
            actions.append(name)
            # Preserve the columns of multiline /\ and \/ lists.
            extra.append(f'NrcEdge{name} ==\n' + ' ' * (column + 2) + body[2:])
        elif re.search(r'<>|~>|\[\]|\b[WS]F_', tokens) and not re.search(r'\[\]\s*\[', tokens):
            temporal.append(name)
            formula = temporal_formula(body)
            extra.append(f'NrcLive{name} == {name if formula == body else formula}')
        else:
            raise Unsupported(f'Unsupported PROPERTY {name} in {path.name}')

    fair = None
    if spec:
        body, _ = definition(spec)
        # The starvation campaign wraps its spec in a scalar-parameter Run.
        if call := re.fullmatch(fr'({NAME})(\((?:TRUE|FALSE|\d+)(?:,(?:TRUE|FALSE|\d+))*\))', body):
            decl = re.search(fr'(?m)^{call[1]}(\({NAME}(?:,{NAME})*\))\s*==', code)
            if not decl:
                raise Unsupported(f'Unsupported SPECIFICATION wrapper: {body}')
            params, args = decl[1][1:-1].split(','), call[2][1:-1].split(',')
            body, _ = definition(call[1], re.escape(decl[1]))
            if len(params) != len(args) or not re.fullmatch(fr'{NAME} /\\ \[\]\[{NAME}{re.escape(decl[1])}\]_{NAME}'
                                                           fr'(?: /\\ [WS]F_{NAME}\({NAME}{re.escape(decl[1])}\))*', body):
                raise Unsupported(f'Expected simple scalar argument forwarding in {call[1]}')
            body = body.replace(decl[1], call[2])
        match = re.fullmatch(fr'((?P<init>{NAME})\s*/\\\s*\[\]\s*\[(?:UNCHANGED\s+)?{NAME}(?:\([\w, ]+\))?\]_'
                             fr'(?:{NAME}|<<[\w, ]+>>))(?:\s*/\\\s*(.+))?', body, re.S)
        if not match:
            raise Unsupported(f'Cannot isolate fairness in {path.name}: {spec}')
        # SANY rejects priming a temporal operator. A spec hidden behind
        # the apparent Init name must not smuggle fairness into NrcBare.
        extra.append(f"NrcInitLevel == ({match['init']})'")
        fair = match[3]
        if fair:
            clause = fr'[WS]F_(?:{NAME}|<<[\w, ]+>>)\({NAME}(?:\([\w, ]+\))?\)'
            conjunction = fr'{clause}(?:\s*/\\\s*{clause})*'
            conditional = fr'\((IF {NAME} = \d+ THEN \(\\A {NAME} \\in {NAME} : {conjunction}\) ELSE TRUE)\)'
            clauses = re.fullmatch(fr'{conjunction}(?:\s*/\\\s*{conditional})?', fair)
            if not clauses:
                raise Unsupported(f'Unsupported fairness clauses in {path.name}: {fair}')
            if clauses[1]:
                fair = fair.replace(clauses[1], temporal_formula(clauses[1]))
            extra.extend([f'NrcBare == {match[1]}', f'NrcFair == {fair}'])
        extra.append(f'NrcSpec == {match[1]}' + (' /\\ NrcFair' if fair else ''))
    if extra:
        end = re.search(r'(?m)^={4,}\s*\Z', source)
        if not end:
            raise Unsupported(f'Expected module terminator in {path.name}')
        path.write_text(source[:end.start()] + '\n'.join(extra) + '\n' + source[end.start():])
    return actions, temporal, fair


def witness(log, graph, kind):
    trace = json.loads(Path(str(log) + '.trace.json').read_text())['counterexample']
    states, edges = trace['state'], trace.get('action', [])
    steps = len(states)-1
    if not states or not all(isinstance(s[1], dict) for s in states):
        raise RuntimeError(f'Invalid {kind} counterexample')
    if kind == 'Invariant':
        return dict(graph=graph, steps=steps, state=states[-1][1])
    cycle = kind == 'Temporal'
    if (len(edges) != steps + int(cycle) or not edges or
            any(edge[0] != states[i] or edge[2] != states[i+1] for i, edge in enumerate(edges[:steps]))):
        raise RuntimeError(f'Disconnected {kind} counterexample')
    if cycle:
        if edges[-1][0] != states[-1] or edges[-1][2] not in states:
            raise RuntimeError('Missing temporal loop')
        return dict(graph=graph, steps=steps, states=[s[1] for s in states], loop=states.index(edges[-1][2]))
    return dict(graph=graph, steps=steps, before=states[-2][1], after=states[-1][1])


def search(runner, work, graph, config, checks, *, temporal=False):
    # Batch implications. TLC stops at the first violation; retire just that
    # implication and repeat until every remaining check has been exhausted.
    remaining = dict(checks)
    while True:
        stem = graph + (next(iter(remaining)) if temporal else str(len(remaining)))
        cfg, log = work / (stem + '.cfg'), work / (stem + '.log')
        cfg.write_text(config + ''.join(f'{"INVARIANT" if kind == "Invariant" else "PROPERTY"} {name}\n'
                                       for name, (kind, _) in remaining.items()))
        command = [sys.executable, '-B', Path(runner).resolve(), 'check', 'Delta.tla',
                   '--config', cfg, '--heap', '256m', '--log', log]
        with subprocess.Popen(command, cwd=work, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True) as process:
            try:
                output, _ = process.communicate(timeout=1800)
            except subprocess.TimeoutExpired:
                # Lite handles SIGTERM by stopping its Java child before exiting.
                process.terminate()
                process.communicate()
                raise
        text = log.read_text() if log.exists() else output
        stats = re.search(r'([\d,]+) distinct states found, 0 states left on queue', text)
        if not process.returncode and stats and 'Model checking completed. No error has been found.' in text:
            distinct = int(stats[1].replace(',', ''))
            if distinct and (not temporal or ('temporal properties for the complete state space' in text
                                              and 'Finished checking temporal properties' in text)):
                return dict(exhausted=True, distinct=distinct)
        violation = re.search(r'Error: (Invariant|Action property|Temporal property) (\w+) (?:is|was) violated', text)
        if (not violation or violation[2] not in remaining or
                violation[1].split()[0] != remaining[violation[2]][0] or
                process.returncode != (12 if violation[1] == 'Invariant' else 13)):
            raise RuntimeError(f'Incomplete TLC search ({stem}, exit {process.returncode}): {text[-2000:]}')
        kind, witnesses = remaining.pop(violation[2])
        witnesses.append(witness(log, graph, kind))
        if temporal:
            return


def compare(old, new, module='MC', old_config=None, new_config=None, runner=None):
    try:
        if not re.fullmatch(NAME, module) or module in STANDARD:
            raise Unsupported(f'Invalid root module: {module}')
        left, constants, before = configuration(old_config or old / (module + '.cfg'))
        right, other, after = configuration(new_config or new / (module + '.cfg'))
        old_props, new_props = left.pop('PROPERTIES', []), right.pop('PROPERTIES', [])
        properties = dict(old=old_props, new=new_props, added=sorted(set(new_props)-set(old_props)),
                          removed=sorted(set(old_props)-set(new_props)))
        specifications = dict(old=left.get('SPECIFICATION'), new=right.get('SPECIFICATION'))
        if other != constants:
            raise Unsupported('Constant assignments differ')
        names = sorted(before & after)
        common = sorted(set(old_props) & set(new_props))
        if not names and not common and not any(specifications.values()):
            raise Unsupported('No common configured checks')
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            variables = stage(old, module, 'Old', work)
            if not variables or variables != stage(new, module, 'New', work):
                raise Unsupported('Expected identical nonempty state variable declarations')
            actions, temporal, old_fair = obligations(work/f'Old{module}.tla', specifications['old'], common)
            other_actions, other_temporal, new_fair = obligations(work/f'New{module}.tla', specifications['new'], common)
            if actions != other_actions or temporal != other_temporal:
                raise Unsupported('PROPERTY changed between action and temporal')
            fair = dict(Old=old_fair, New=new_fair)
            if not names and not common and not any(fair.values()):
                raise Unsupported('No common configured checks')
            lines = ['---- MODULE Delta ----', 'VARIABLES ' + ', '.join(sorted(variables))]
            if constants:
                lines.append('CONSTANTS ' + ', '.join(constants))
            lines.extend([f'Old == INSTANCE Old{module}', f'New == INSTANCE New{module}'])
            for side, ops, props in [('Old', left, old_props), ('New', right, new_props)]:
                for key, op in ops.items():
                    if key == 'SPECIFICATION':
                        op = 'NrcSpec'
                    lines.append(f'{side}{key} == {side}!{op}')
                # Require the references to resolve, without asking TLC to
                # evaluate action/temporal formulas as state predicates.
                for i, op in enumerate(props):
                    lines.append(f'{side}Property{i} == {side}!{op}')
            # Even after both witnesses, evaluate both predicates on every
            # reachable state. Undefined values must never count as evidence.
            lines.append('DeltaVars == <<' + ', '.join(sorted(variables)) + '>>')
            lines.append('Defined ==\n    /\\ TRUE')
            lines.extend(f'    /\\ IF {side}!{name} THEN TRUE ELSE TRUE'
                         for name in names for side in ('Old', 'New'))
            if actions:
                lines.append('EdgesDefined == [][')
                lines.extend(f'    /\\ IF {side}!NrcEdge{name} THEN TRUE ELSE TRUE'
                             for name in actions for side in ('Old', 'New'))
                lines.append(']_DeltaVars')
            if any(fair.values()):
                for side, clauses in fair.items():
                    if clauses:
                        lines.append(f'{side}Bare == {side}!NrcBare')
                    # TLC folds literal TRUE before its temporal search. Use
                    # a state-dependent tautology for unrestricted behavior.
                    formula = f'{side}!NrcFair' if clauses else '<>(DeltaVars = DeltaVars)'
                    lines.append(f'{side}Fair == {formula}')
            checks, live, fairness_checks = {}, {}, {}
            results, edges, behaviors, fairness = {}, {}, {}, {}
            for kind, group, target in [('Invariant', names, results), ('Action', actions, edges),
                                        ('Temporal', temporal, behaviors),
                                        ('Fairness', ['assumptions'] if any(fair.values()) else [], fairness)]:
                for i, name in enumerate(group):
                    row = target[name] = dict(old_only=[], new_only=[])
                    for first, second in [('Old', 'New'), ('New', 'Old')]:
                        check = f'{first}{kind}{i}'
                        found = row[first.lower() + '_only']
                        if kind == 'Fairness':
                            expr = f'{first}Fair => {second}Fair'
                            fairness_checks[check] = ('Temporal', found)
                        elif kind == 'Action':
                            expr = f'[][{first}!NrcEdge{name} => {second}!NrcEdge{name}]_DeltaVars'
                            checks[check] = (kind, found)
                        elif kind == 'Temporal':
                            # A mode guard may reduce a consequent to TRUE.
                            # Retain a temporal search even in that mode.
                            expr = f'{first}!NrcLive{name} => ({second}!NrcLive{name} /\\ <>(DeltaVars = DeltaVars))'
                            live[check] = (kind, found)
                        else:
                            expr = f'{first}!{name} => {second}!{name}'
                            checks[check] = (kind, found)
                        lines.append(f'{check} == {expr}')
            (work / 'Delta.tla').write_text('\n'.join(lines + ['====', '']))
            if runner is None:
                runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'],
                                                 cwd=ROOT, text=True).strip()
            config = ''.join(f'CONSTANT {k} = {v}\n' for k, v in constants.items())
            graphs = {}
            for side, ops in [('Old', left), ('New', right)]:
                cfg = config + ''.join(f'{key} {side}{key}\n' for key in ops) + 'CHECK_DEADLOCK FALSE\n'
                safety = cfg + 'INVARIANT Defined\n' + ('PROPERTY EdgesDefined\n' if actions else '')
                graphs[side.lower()] = search(runner, work, side.lower(), safety, checks)
                bare = config + f'SPECIFICATION {side}Bare\nCHECK_DEADLOCK FALSE\n' if fair[side] else cfg
                # A combined liveness check can hide which implication failed.
                for settings, batch in [(cfg, live), (bare, fairness_checks)]:
                    for check, item in batch.items():
                        search(runner, work, side.lower(), settings, {check: item}, temporal=True)
            rows = [*results.values(), *edges.values(), *behaviors.values(), *fairness.values()]
            for result in rows:
                if result['old_only']:
                    result['relation'] = 'incomparable' if result['new_only'] else 'strengthened'
                else:
                    result['relation'] = 'weakened' if result['new_only'] else 'equivalent'
            not_compared = [f'PROPERTY {name} {change}' for change in ('added', 'removed') for name in properties[change]]
            revised = before-after or any(r['relation'] != 'equivalent' for r in rows)
            return dict(status='ok', module=module, constants=constants, graphs=graphs,
                        scope='bounded states, transitions, configured behaviors and fairness on unrestricted graphs',
                        properties=properties, specifications=specifications, actions=edges, temporal=behaviors,
                        fairness=fairness.get('assumptions'),
                        not_compared=not_compared, review_required=bool(not_compared or revised),
                        invariants=results, added=sorted(after-before), removed=sorted(before-after))
    except Unsupported as exc:
        return dict(status='unsupported', reason=str(exc))
    except (OSError, subprocess.SubprocessError, RuntimeError, ValueError, TypeError, KeyError, IndexError) as exc:
        return dict(status='error', reason=str(exc))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('old', type=Path)
    parser.add_argument('new', type=Path)
    parser.add_argument('--module', default='MC', help='root module name without .tla (default MC)')
    for side in ('old', 'new'):
        parser.add_argument(f'--{side}-config', type=Path, help=f'default: {side}/MODULE.cfg')
    result = compare(**vars(parser.parse_args()))
    print(json.dumps(result, indent=2, sort_keys=True))
    return {'ok': 0, 'unsupported': 2, 'error': 1}[result['status']]


if __name__ == '__main__':
    sys.exit(main())
