"""Compare named state invariants over the union of two bounded TLC graphs.

Each graph is explored separately: never alternate old and new actions. Both
predicates see the very same state via named INSTANCEs, including their own
helpers. A witness is a counterexample to one direction of implication, not a
failure of either original model check. Absence requires an exhausted BFS.
TLC supplies the graph even for SPECIFICATION. Action and temporal properties
and fairness are not compared; they require a separate review.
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
        elif match := re.fullmatch(fr'CONSTANTS?\s+({NAME})\s*=\s*(\d+|TRUE|FALSE)', line):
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
    # Rewrite only module headers and local EXTENDS edges. Leave operator
    # binding, substitution, level checking and evaluation entirely to TLC.
    variables, staged = set(), set()

    def copy(name):
        if name in staged:
            return prefix + name
        path = folder / (name + '.tla')
        if name in STANDARD and not path.exists():
            return name
        staged.add(name)
        source = path.read_text()
        code = re.sub(r'\\\*[^\n]*', '', source)
        if '(*' in code or re.search(r'\bINSTANCE\b', code) or len(re.findall(r'\bMODULE\b', code)) != 1:
            raise Unsupported(f'Expected flat modules with EXTENDS only: {path}')
        header = re.match(fr'\s*-{{4,}}\s+MODULE\s+({re.escape(name)})\s+-{{4,}}', source)
        if not header:
            raise Unsupported(f'Unexpected module header: {path}')
        source = source[:header.start(1)] + prefix + source[header.start(1):]
        for decl in re.finditer(fr'(?m)^\s*VARIABLES?\s+({NAME}(?:\s*,\s*{NAME})*)\s*$', code):
            variables.update(re.findall(NAME, decl[1]))
        if re.search(r'\bEXTENDS\b', code):
            extends = re.search(fr'(?m)^[ \t]*EXTENDS[ \t]+({NAME}(?:[ \t]*,[ \t]*{NAME})*)[ \t]*(?:\\\*.*)?$', source)
            if not extends:
                raise Unsupported(f'Expected single-line EXTENDS in {path}')
            imports = [copy(dep) for dep in re.findall(NAME, extends[1])]
            source = source[:extends.start(1)] + ', '.join(imports) + source[extends.end(1):]
        (work / (prefix + name + '.tla')).write_text(source)
        return prefix + name

    copy(module)
    return variables


def search(runner, work, graph, config, checks, results):
    # Batch implications. TLC stops at the first violation; retire just that
    # implication and repeat until every remaining check has been exhausted.
    remaining = dict(checks)
    while True:
        stem = f'{graph}{len(remaining)}'
        cfg, log = work / (stem + '.cfg'), work / (stem + '.log')
        cfg.write_text(config + 'INVARIANTS Defined ' + ' '.join(remaining) + '\n')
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
            if distinct:
                return dict(exhausted=True, distinct=distinct)
        violation = re.search(r'Invariant (\w+) is violated', text)
        if process.returncode != 12 or not violation or violation[1] not in remaining:
            raise RuntimeError(f'Incomplete TLC search ({graph}, exit {process.returncode}): {text[-2000:]}')
        name, direction = remaining.pop(violation[1])
        trace = json.loads(Path(str(log) + '.trace.json').read_text())['counterexample']['state']
        if not trace or not isinstance(trace[-1][1], dict):
            raise RuntimeError(f'Invalid counterexample for {name}')
        results[name][direction].append(dict(graph=graph, steps=len(trace)-1, state=trace[-1][1]))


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
        if not names:
            raise Unsupported('No common configured state invariants')
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            variables = stage(old, module, 'Old', work)
            if not variables or variables != stage(new, module, 'New', work):
                raise Unsupported('Expected identical nonempty state variable declarations')
            lines = ['---- MODULE Delta ----', 'VARIABLES ' + ', '.join(sorted(variables))]
            if constants:
                lines.append('CONSTANTS ' + ', '.join(constants))
            lines.extend([f'Old == INSTANCE Old{module}', f'New == INSTANCE New{module}'])
            for side, ops, props in [('Old', left, old_props), ('New', right, new_props)]:
                for key, op in ops.items():
                    lines.append(f'{side}{key} == {side}!{op}')
                # Require the references to resolve, without asking TLC to
                # evaluate action/temporal formulas as state predicates.
                for i, op in enumerate(props):
                    lines.append(f'{side}Property{i} == {side}!{op}')
            # Even after both witnesses, evaluate both predicates on every
            # reachable state. Undefined values must never count as evidence.
            lines.append('Defined ==')
            lines.extend(f'    /\\ IF {side}!{name} THEN TRUE ELSE TRUE'
                         for name in names for side in ('Old', 'New'))
            checks = {}
            results = {name: dict(old_only=[], new_only=[]) for name in names}
            for i, name in enumerate(names):
                for first, second in [('Old', 'New'), ('New', 'Old')]:
                    check = f'{first}Only{i}'
                    checks[check] = (name, first.lower() + '_only')
                    lines.append(f'{check} == {first}!{name} => {second}!{name}')
            (work / 'Delta.tla').write_text('\n'.join(lines + ['====', '']))
            if runner is None:
                runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'],
                                                 cwd=ROOT, text=True).strip()
            config = ''.join(f'CONSTANT {k} = {v}\n' for k, v in constants.items())
            graphs = {}
            for side, ops in [('Old', left), ('New', right)]:
                cfg = config + ''.join(f'{key} {side}{key}\n' for key in ops) + 'CHECK_DEADLOCK FALSE\n'
                graphs[side.lower()] = search(runner, work, side.lower(), cfg, checks, results)
            for result in results.values():
                if result['old_only']:
                    result['relation'] = 'incomparable' if result['new_only'] else 'strengthened'
                else:
                    result['relation'] = 'weakened' if result['new_only'] else 'equivalent'
            not_compared = []
            if old_props or new_props:
                not_compared.append('PROPERTY/PROPERTIES (action and temporal semantics)')
            if any(specifications.values()):
                not_compared.append('SPECIFICATION behavior and fairness beyond state reachability')
            revised = before-after or any(r['relation'] != 'equivalent' for r in results.values())
            return dict(status='ok', module=module, constants=constants, graphs=graphs,
                        scope='state invariants only', properties=properties, specifications=specifications,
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
