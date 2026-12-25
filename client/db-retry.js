// Retry only explicit pre-admission refusals. Never retry a lost response or
// carry a mutation across WebSocket sessions: its outcome may be unknown.
window.NRCDBRetry = {
  // Encode before registering the RPC. An invalid explicit ID must not leave a
  // pending callback, and retries must copy the whole envelope unchanged.
  operation(packet, options) {
    const id = options?.operationId ?? crypto.getRandomValues(new Uint8Array(16));
    const revision = options?.ifUpdatedAt;
    // A form that asked for a guard must not turn a missing revision into
    // the legacy, unconditional operation.
    if (Object.hasOwn(options ?? {}, "ifUpdatedAt") && !revision) {
      const message = "Missing record revision — reload before saving";
      if (!options.onError) throw new Error(message);
      options.onError({ message });
      return null;
    }
    return window.NRCFrames.encodeOperation(packet, id, revision);
  },
  create({ getSocket, send, dispatch, decode }) {
    const pending = new Map();
    let bytes = 0;
    const codes = new Map([["db_connection_overloaded", 50], ["db_worker_overloaded", 150]]);
    function remove(id) {
      const entry = pending.get(id);
      if (!entry) return;
      clearTimeout(entry.expiry);
      clearTimeout(entry.retry);
      bytes -= entry.packet.byteLength;
      pending.delete(id);
    }
    function clear() {
      for (const id of pending.keys()) remove(id);
    }
    function track(packet, id) {
      if (!id || !(packet instanceof ArrayBuffer) || packet.byteLength < 2) return;
      id = id >>> 0;
      remove(id);
      // A short, bounded retry window. If tracking is full, the normal error
      // path still works; no request is dropped or delayed here.
      if (pending.size >= 128 || packet.byteLength > 8 * 1024 * 1024 - bytes) return;
      const wire = window.NRCFrames;
      const outer = wire.opcode(new DataView(packet));
      let requestOpcode = outer;
      if (outer === 81) {
        const inner = new DataView(packet, 18);
        requestOpcode = inner.getUint16(0) === 0xffff ? inner.getUint16(10) : wire.opcode(inner);
      }
      const entry = { packet: packet.slice(0), requestOpcode, socket: getSocket(), attempts: 0,
        deadline: performance.now() + 2000, retry: null, expiry: null, refusal: null };
      pending.set(id, entry);
      bytes += entry.packet.byteLength;
      entry.expiry = setTimeout(() => {
        const refusal = entry.retry !== null ? entry.refusal : null;
        remove(id);
        if (refusal && getSocket() === entry.socket && entry.socket?.readyState === 1) dispatch(refusal);
      }, 2000);
    }
    function receive(view) {
      if (!pending.size || view.byteLength < 2) return false;
      const wire = window.NRCFrames;
      const receipt = wire.retryReceipt(view);
      if (receipt) {
        const entry = pending.get(receipt.id);
        if (entry && entry.requestOpcode === receipt.request) remove(receipt.id);
        return false;
      }
      if (!wire.canCarryRefusal(view)) return false;
      const opcode = wire.opcode(view);
      let response;
      try { response = decode(view); } catch { return false; }
      const code = response?.errorMsg ?? response?.error ?? response?.message ?? response?.page?.error;
      const id = response.correlationId >>> 0;
      const entry = pending.get(id);
      if (!entry) return false;
      const { requestOpcode } = entry;
      if (opcode === 104) {
        if (response.originOpcode !== requestOpcode) return false;
      } else {
        const requests = {123:[16,17,18], 134:[20,21,22,23,24], 135:[25,60], 136:[26], 138:[28], 164:[56], 167:[59], 168:[62]};
        if (!requests[opcode]?.includes(requestOpcode)) return false;
      }
      if (!codes.has(code)) { remove(id); return false; }
      if (getSocket() !== entry.socket || entry.attempts >= 3 || performance.now() >= entry.deadline) {
        remove(id); return false;
      }
      if (entry.retry !== null) return true;
      const base = codes.get(code) * 2 ** entry.attempts;
      const delay = base + Math.random() * base / 2;
      if (performance.now() + delay >= entry.deadline) { remove(id); return false; }
      entry.refusal = view.buffer.slice(view.byteOffset, view.byteOffset + view.byteLength);
      entry.retry = setTimeout(() => {
        entry.retry = null;
        if (getSocket() !== entry.socket || entry.socket?.readyState !== 1) { remove(id); return; }
        if (performance.now() >= entry.deadline) {
          const refusal = entry.refusal; remove(id); dispatch(refusal); return;
        }
        entry.attempts++;
        send(entry.packet);
      }, delay);
      return true;
    }
    return { track, receive, clear, remove };
  },
};

// Unlike admission retries, this journal never sends anything. A user must
// reopen the same record and explicitly resume the outstanding operation.
window.NRCRecovery = (() => {
  let scope = null;
  let owner = null;
  let generation = 0;
  function unavailable() {
    return scope === null || owner !== ws || owner.readyState !== WebSocket.OPEN;
  }
  async function identify() {
    const socket = ws;
    if (socket?.readyState !== WebSocket.OPEN) return false;
    const request = ++generation;
    scope = null;
    let identity = null;
    try {
      const response = await fetch("/api/features", { cache: "no-store", signal: AbortSignal.timeout(3000) });
      const value = response.headers.get("X-NRC-Recovery-Scope");
      if (response.ok && /^[a-f0-9]{64}$/.test(value)) identity = value;
      // Only a legacy deployment with no outstanding retries can safely use
      // page-local keys. A transient failure must not hide a prior submission.
      else if ((response.ok || response.status === 404) && !value &&
               !Object.keys(localStorage).some(k => k.startsWith("nrc:pending:v1:"))) identity = "";
    } catch { /* Keep reading available while recovery identity is unknown. */ }
    if (request !== generation || socket !== ws || socket.readyState !== WebSocket.OPEN) return false;
    owner = socket;
    scope = identity;
    return true;
  }
  function key(...parts) {
    if (unavailable() || !scope || !myNickname || !currentWorkspaceId) return null;
    return "nrc:pending:v1:" + JSON.stringify([scope, currentWorkspaceId, myNickname, ...parts]);
  }
  function read(name) {
    if (!name || unavailable()) return null;
    try { return JSON.parse(localStorage.getItem(name)); }
    catch { return null; }
  }
  // All tabs compare and change one slot under the same origin lock. Never
  // hold it across a network wait. A retry must still own a nonempty slot.
  async function save(name, record, replaces = null, current = () => true) {
    if (unavailable()) return false;
    if (!name) return current();
    const value = JSON.stringify(record);
    try {
      return await navigator.locks.request(name, () => {
        if (unavailable() || !current()) return false;
        const prior = localStorage.getItem(name);
        if (prior !== (replaces ? JSON.stringify(replaces) : null)) throw new Error();
        if (prior !== value) localStorage.setItem(name, value);
        return true;
      });
    } catch {
      throw new Error("Cannot save retry. Check browser storage or reopen the pending operation.");
    }
  }
  async function clear(name, record, current = () => true) {
    if (!name) return true;
    try {
      return await navigator.locks.request(name, () => {
        if (!current() || localStorage.getItem(name) !== JSON.stringify(record)) return false;
        localStorage.removeItem(name);
        return true;
      });
    } catch { return false; }
  }
  function validId(id) {
    return Array.isArray(id) && id.length === 16 && id.some(Boolean) &&
      id.every(n => Number.isInteger(n) && n >= 0 && n <= 255);
  }
  return { identify, key, read, save, clear, validId, unavailable };
})();
