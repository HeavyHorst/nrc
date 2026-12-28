"""Closed-profile comment (cut 4) and delayed File link (cut 5) witnesses."""
import hashlib


FILE = [
    ('upload', 'Upload', 'journal uploads', 'completed uploadFile response and observed HTTP POST count before save'),
    ('setItem', None, 'journal saved', ''),
    ('send', None, 'journal event key', ''),
    ('success', 'Store', 'journal event assets receipts', 'correlated File callback and SQLite File, attachment and operation receipt before linking'),
    ('lookup', 'Reconcile', 'journal edges pc', 'matching scoped company-to-File edges and actual .some result before the linkExisting branch'),
    ('send', 'Link', 'journal event linkKeys links', 'wrapped link ID and submission count at ws.send, including the held packet'),
    ('reopened', None, 'before saved', ''),
    ('restore', None, 'journal key', ''),
    ('send', None, 'journal event key', ''),
    ('success', 'Store', 'journal event assets receipts', ''),
    ('lookup', 'Reconcile', 'journal edges pc', ''),
    ('late', 'Late', 'journal event assets edges receipts', 'held packet success on the delayed socket and SQLite edge, endpoints and receipts before retry send'),
    ('send', 'Link', 'journal event linkKeys links', ''),
    ('success', 'StoreEdge', 'journal event assets edges receipts edgeReplay', 'correlated edge callback with refreshed ID and SQLite edge and receipts before clearing'),
    ('removeItem', None, 'journal', ''),
]


def file_rows(row):
    steps = row['journalSteps']
    if ([s['op'] for s in steps] != [s[0] for s in FILE]
            or row['events'] != [1, 30, 140, 40, 2, 3, 30, 186, 150, 40, 186]
            or row['observation'] != [5, 1, 2, 1, 2, 1, 1, 1, 1, 0]):
        raise ValueError('wrong delayed link sequence')
    slot = steps[1]['stored']
    create, link, blob = slot
    payload = f"Recovery test for {steps[0]['workspace']}\n".encode()
    if (blob != 'att_'+hashlib.sha256(payload).hexdigest()[:32] or steps[0]['fileId'] != blob
            or steps[0]['size'] != len(payload) or create == link or steps[7]['keys'] != slot[:2]):
        raise ValueError('wrong upload or restored keys')
    for key in (create, link):
        if (not isinstance(key, list) or len(key) != 16 or not any(key)
                or any(type(b) is not int or not 0 <= b <= 255 for b in key)):
            raise ValueError('bad operation ID')
    for i, s in enumerate(steps):
        pending = 0 < i < len(steps)-1
        if s['count'] != int(pending) or s['stored'] != (slot if pending else None):
            raise ValueError('wrong File journal at '+s['op'])
    for send, reply, opcode, event in [(2, 3, 30, 140), (5, 11, 40, 150), (8, 9, 30, 186), (12, 13, 40, 186)]:
        a, b = steps[send], steps[reply]
        if (a['opcode'] != opcode or a['key'] != (create if opcode == 30 else link)
                or a['held'] is not (send == 5) or a['reply'] != event
                or type(a['correlation']) is not int or not 0 < a['correlation'] <= 0xffffffff
                or b['correlation'] != a['correlation'] or (send != 5 and b['replay'] is not (event == 186))):
            raise ValueError('wrong File request or callback')
    if steps[11]['key'] != link or steps[11]['opcode'] != steps[5]['reply']:
        raise ValueError('wrong delayed packet')

    def db_id(value):
        return f'{int(value):016X}'

    company, asset, edge = (db_id(steps[i][k]) for i, k in [(4, 'source'), (3, 'entity'), (11, 'entity')])
    if company == asset or steps[9]['entity'] != steps[3]['entity'] or steps[13]['entity'] != steps[11]['entity']:
        raise ValueError('wrong replay entity')
    keys = {bytes(create).hex(): 1, bytes(link).hex(): 11}
    rows, links = [], []
    for i, step in enumerate(steps):
        values = [step['count']]
        op = step['op']
        if op == 'upload':
            values.append(step['uploads'])
        elif op in ('setItem', 'reopened', 'restore'):
            values.append(keys[bytes(step['stored'][0]).hex()])
        elif op == 'send':
            key = keys[bytes(step['key']).hex()]
            values.extend([step['opcode'], key])
            if step['opcode'] == 40:
                links.append(key)
                values.append(len(links))
        elif op == 'lookup':
            page = step['page']
            if (step['type'] != 1 or db_id(step['source']) != company or db_id(step['target']) != asset
                    or page['source'] != step['source'] or page['type'] != step['type']
                    or page['more'] is not False or page['edges'] != []):
                raise ValueError('wrong reconciliation callback')
            expected = [1, step['source'], 1, step['target'], 2]
            matches = step['scoped'].count(expected)
            if step['existing'] is not bool(matches) or matches != 0:
                raise ValueError('wrong scoped link decision')
            values.extend([matches, int(step['existing']), len(page['edges'])])
        elif op in ('success', 'late'):
            db = step['db']
            linked = i in (11, 13)
            receipts = [[bytes(create).hex(), 30, asset]]
            if linked:
                receipts.append([bytes(link).hex(), 40, edge])
            if (sorted(db['assets']) != sorted([[asset, 3], [company, 8]]) or db['attachments'] != [[asset, blob]]
                    or db['edges'] != ([[edge, 1, company, 1, asset, 2]] if linked else [])
                    or sorted(db['receipts']) != sorted(receipts)):
                raise ValueError('wrong SQLite callback snapshot')
            values.extend([steps[5 if op == 'late' else i-1]['reply'], sum(t == 3 for _, t in db['assets'])])
            if linked:
                values.append(len(db['edges']))
            values.extend(sorted(keys[k] for k, _, _ in db['receipts']))
            if i == 13:
                values.append(int(step['replay']))
        rows.append(values)
    return rows


def wrapper(data):
    return rf'''---- MODULE BrowserTrace ----
EXTENDS MC
VARIABLES i, initialFile
FileRun == INSTANCE MC WITH s <- initialFile
Log == <<{data}>>
Start == Init /\ ~s.file /\ i=0 /\ FileRun!Init /\ initialFile.file
Match == CASE i=0 -> Save /\ Log[1] = <<s'.journal,s'.saved>>
           [] i=1 -> Create /\ Log[2] = <<s'.journal,s'.saved,s'.key>> /\ Log[2][3] \in s'.createKeys
           [] i=2 -> Store /\ s'.event=140
           [] i=3 -> Restart /\ Log[3] = <<s'.before,s'.saved>>
           [] i=4 -> Resume /\ Log[4] = <<s'.journal,s'.saved,s'.key>>
           [] i=5 -> Create /\ Log[5] = <<s'.journal,s'.saved,s'.key>> /\ Log[5][3] \in s'.createKeys
           [] i=6 -> Store /\ s'.event=186 /\ Log[6] = <<s'.journal,s'.saved,s'.event>> /\ Log[6][2]=Log[5][3]
           [] i=7 -> Finish /\ Log[7] = <<s'.journal>>
           [] i=8 -> s.pc="done" /\ s'=initialFile
           [] i=9 -> Upload /\ Log[8] = <<s'.journal,s'.uploads>>
           [] i=10 -> Save /\ Log[9] = <<s'.journal,s'.saved>>
           [] i=11 \/ i=17 -> Create /\ Log[i-1] = <<s'.journal,s'.event,s'.key>>
           [] i=12 \/ i=18 -> Store /\ Log[i-1] = <<s'.journal,s'.event,s'.assets,s'.key>>
                                /\ Cardinality(s'.receipts)=1 /\ Log[i-1][4] \in s'.receipts
           [] i=13 \/ i=19 -> Reconcile /\ Log[i-1] = <<s'.journal,s'.edges,IF s'.pc="linked" THEN 1 ELSE 0,0>>
           [] i=14 \/ i=21 -> Link /\ Log[i-1] = <<s'.journal,s'.event,LinkKey,s'.links>>
                               /\ Cardinality(s'.linkKeys)=1 /\ Log[i-1][3] \in s'.linkKeys
           [] i=15 -> Restart /\ Log[14] = <<s'.before,s'.saved>> /\ s'.held=Log[13][3]
           [] i=16 -> Resume /\ Log[15] = <<s'.journal,s'.key>>
           [] i=20 -> Late /\ Log[19] = <<s'.journal,s'.event,s'.assets,s'.edges,s'.key,s.held>>
                      /\ Cardinality(s'.receipts)=2 /\ Log[19][5] \in s'.receipts /\ Log[19][6] \in s'.receipts /\ s'.held=0
           [] i=22 -> StoreEdge /\ Log[21] = <<s'.journal,s'.event,s'.assets,s'.edges,s'.key,LinkKey,IF s'.edgeReplay THEN 1 ELSE 0>>
                      /\ Cardinality(s'.receipts)=2 /\ Log[21][5] \in s'.receipts /\ Log[21][6] \in s'.receipts
           [] i=23 -> Finish /\ Log[22] = <<s'.journal>>
           [] OTHER -> FALSE
Step == (Match /\ i'=i+1 /\ UNCHANGED initialFile) \/ UNCHANGED <<s,i,initialFile>>
Missing == ~(i=24 /\ s.pc="done")
====
'''
