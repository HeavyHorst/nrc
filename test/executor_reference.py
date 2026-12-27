"""Observable invariants for the four-command, one-port executor probe.

The worker owns admission and delivery. The two other logs describe serial
lanes, not a global event order. A call can take effect anywhere in its time
box, so cross-owner comparisons must allow overlapping calls.
"""

KEYS = {1: 1, 2: 1, 3: 2, 4: (1 << 32) | 1}


def _require(condition):
    if not condition:
        raise ValueError("inconsistent executor history")


def _visibility(transactions, writers):
    # The insert precedes both writer observations. The reader pins its
    # snapshot on its first step, not at BEGIN or at the end of the query.
    _require(set(transactions) == set(KEYS) and set(writers) == {2, 3})
    prefixes = [0]
    commits = []
    for index, job in enumerate(writers, 1):
        tx = transactions[job]
        prefixes.append(prefixes[-1] | (1 << (job - 2)))
        _require(tx["rows_before"] == index)
        commits.append((tx["point_start"], tx["point_stop"]))

    previous = 0
    for job, tx in transactions.items():
        count = tx["rows_before"]
        _require(0 <= count <= len(writers) and count == tx["rows_after"])
        _require(tx["ids_before"] == tx["ids_after"] == prefixes[count])
        _require(tx["start"] <= tx["point_start"] < tx["point_stop"] <= tx["stop"])
        if job in writers:
            _require(tx["sql_stop"] <= tx["point_start"])
            continue
        _require(count >= previous)
        previous = count
        if job == 1:
            # Job 2 cannot execute until this transaction has ended.
            _require(2 not in writers[:count])
        earliest, latest = tx["point_start"], tx["point_stop"]
        _require(latest <= tx["sql_start"])
        for position, (begin, end) in enumerate(commits):
            if position < count:
                earliest = max(earliest, begin)
            else:
                latest = min(latest, end)
        _require(earliest <= latest)


def _worker(worker, lanes):
    # receive() drains the writer queue, then the reader queue, before
    # selecting from the accumulated list. A skipped writer blocks writers
    # behind it, but does not block a ready reader.
    queues = [[e for e in lane if e["op"] == "publish"] for lane in lanes]
    writers = {e["job"] for e in queues[0]}
    pending = []
    submitted = {}
    released = {job: [] for job in KEYS}
    held = set()
    lane = 0
    received = None
    for event in worker:
        job = event["job"]
        op = event["op"]
        if received is not None:
            _require(op == "release" and received == job)
            received = None
            released[job].append(event)
            if not event["more"]:
                held.remove(job)
        elif len(submitted) < 4:
            _require(op == "submit" and job == len(submitted) + 1)
            submitted[job] = event
            held.add(job)
        elif lane < 2:
            queue = queues[lane]
            if op == "empty":
                _require(job == lane + 1)
                _require(not queue or event["start"] <= queue[0]["stop"])
                lane += 1
            else:
                _require(op == "pop" and queue)
                chunk = queue.pop(0)
                _require(chunk["job"] == job and chunk["start"] <= event["stop"])
                pending.append(job)
        else:
            lane = 0
            blocked = False
            for candidate in pending:
                if candidate == 2 and 1 in held:
                    blocked = candidate in writers
                elif not (blocked and candidate in writers):
                    received = candidate
                    break
            if received is None:
                _require(op == "miss")
            else:
                _require(op == "receive" and job == received)
                _require(event["counter"] == event["sequence"] - int(event["more"]))
                pending.remove(job)
        _require(event["credits"] == len(held))
    _require(not held and len(submitted) == 4 and not any(queues) and not pending and lane == 0 and received is None)
    return submitted, released


def _check(case, owners):
    _require(len(owners) == 3)
    for log in owners:
        for event in log:
            job = event["job"]
            _require(event["start"] <= event["stop"])
            if event["op"] in ("empty", "miss"):
                continue
            _require(int(event["key"]) == KEYS[job])
            _require(event["sequence"] == (2 if job == 2 else 1))
        for left, right in zip(log, log[1:]):
            _require(left["stop"] <= right["start"])

    writer, reader, worker = owners
    lanes = (writer, reader)
    streaming = case in ("reader", "writer", "read_failure")
    sql = case in ("long_reader", "long_writer", "visible_first")
    _require(streaming or sql or case == "merge")
    writer_jobs = {1, 3} if case in ("writer", "read_failure") else {2, 3}
    _require({e["job"] for e in writer} == writer_jobs)
    _require({e["job"] for e in reader} == KEYS.keys() - writer_jobs)

    submitted, released = _worker(worker, (writer, reader))

    lane_events = {job: [] for job in KEYS}
    transactions = {}
    for lane in lanes:
        active = None
        for event in lane:
            job = event["job"]
            _require(active is None or active == job)
            active = job
            if event["op"] == "publish" or (streaming and job == 1 and event["op"] == "finish"):
                active = None
            _require(submitted[job]["start"] <= event["stop"])
            lane_events[job].append(event)
            if event["op"] == "execute":
                _require(job not in transactions and event["status"] == 0)
                _require(event["start"] <= event["sql_start"] <= event["sql_stop"] <= event["stop"])
                transactions[job] = event

    stores = {}
    finishes = {}
    for job, events in lane_events.items():
        expected = ["take"] + (["execute"] if sql else [])
        if streaming and job == 1:
            expected += ["publish", "publish", "store", "finish"]
        else:
            expected += ["store", "finish", "publish"]
        _require([e["op"] for e in events] == expected)
        stores[job], = [e for e in events if e["op"] == "store"]
        finishes[job], = [e for e in events if e["op"] == "finish"]
        chunks = [e for e in events if e["op"] == "publish"]
        _require(len(chunks) == len(released[job]) <= (2 if job == 1 else 1))
        for op in ("pop", "receive", "release"):
            observations = [e for e in worker if e["op"] == op and e["job"] == job]
            _require(len(observations) == len(chunks))
            for observation, chunk in zip(observations, chunks):
                _require(all(observation[k] == chunk[k] for k in ("more", "failed", "status", "frames")))
        for index, (chunk, result) in enumerate(zip(chunks, released[job])):
            _require(chunk["start"] <= result["stop"])
            if index:
                _require(released[job][index - 1]["start"] <= chunk["stop"])
            _require(result["more"] == (streaming and job == 1 and index == 0))
            _require(result["failed"] == (case == "read_failure" and index == 1))
            if result["failed"]:
                _require(result["status"] == 10 and result["frames"] == 0)
            else:
                _require(result.get("status", 0) == 0)

    # Only job 2 has a predecessor. A normal transaction can advance the
    # execution frontier before publication. A spool waits for final return.
    frontier = stores[1]["start"]
    if streaming:
        _require(released[1][-1]["start"] <= stores[1]["stop"])
        frontier = max(frontier, released[1][-1]["start"])
    finished_by = stores[1]["stop"]
    for job, event in finishes.items():
        # A separate atomic load after the store can see the successor.
        if job == 1 and event["counter"] == 2:
            _require(stores[2]["start"] <= event["stop"])
        else:
            _require(event["counter"] == event["sequence"])
            if job == 1:
                _require(event["start"] <= stores[2]["stop"])
    _require(frontier <= lane_events[2][0]["stop"])
    if 2 in transactions:
        _require(frontier <= transactions[2]["start"])

    # A ready head cannot be bypassed. Job 2 may be skipped while blocked;
    # writer publications, unlike reads, cannot be bypassed at delivery.
    for lane in lanes:
        jobs = dict.fromkeys(e["job"] for e in lane)
        first, second = jobs
        if first > second:
            _require(second == 2 and submitted[first]["start"] <= finished_by)
        # In these workloads even read 2 is ready at publication: its
        # writer predecessor streamed and has already been released.
        publications = [e["job"] for e in lane if e["op"] == "publish"]
        deliveries = [e["job"] for e in worker if e["op"] == "release" and e["job"] in jobs]
        _require(publications == deliveries and publications[0] == first)
    if streaming and 1 in writer_jobs:
        _require(frontier <= lane_events[3][0]["stop"])
    if transactions:
        _require(not streaming)
        _visibility(transactions, list(dict.fromkeys(e["job"] for e in writer)))


def accepts(case, owners):
    try:
        _check(case, owners)
    except (ValueError, KeyError, IndexError):
        return False
    return True
