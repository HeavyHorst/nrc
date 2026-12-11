// Indexed task pages have their own ordered membership, independent of the
// shared entity cache used by references, graph loading and live updates.
(function () {
  const { encodeTaskQuery } = window.NRCTaskWire;

  function createTaskQueryController(options) {
    let state = { mode: "idle", roomId: null, tasks: new Map(), hasMore: false, total: 0 };
    let signature = null;
    let pending = null;
    let projectRequest = null;
    let projectRoom = null;
    let assigneeRequest = null;
    let assignees = null;
    let refreshTimer = null;
    const projects = new Map();
    const pageRequests = new Map();
    function requestPage(query, cursor = null, retry = true) {
      if (!options.isReady()) return Promise.reject(new Error("Offline"));
      query = { statusMask: 15, assignee: null, project: null, color: 255, blocked: null, overdueBefore: 0n, ...query };
      cursor = cursor && { ...cursor };
      return new Promise((resolve, reject) => {
        const correlationId = options.nextId();
        const timer = setTimeout(() => {
          pageRequests.delete(correlationId);
          reject(new Error("Task page timed out"));
        }, 15000);
        pageRequests.set(correlationId, { resolve, reject, timer, query, cursor, retry, readVersion: options.readVersion?.() });
        options.send(encodeTaskQuery(query, cursor, correlationId), correlationId);
      });
    }
    const notify = () => options.onChange?.();
    function cancelPage() {
      if (pending) clearTimeout(pending.timer);
      pending = null;
    }
    function currentQuery() {
      const f = options.getFilters();
      return {
        roomId: "0", statusMask: f.status === null ? 15 : f.status === "open" ? 7 : 1 << f.status,
        sort: options.getSort().column,
        descending: options.getSort().column !== "workOrder" && options.getSort().direction === "desc",
        assignee: f.assignee === "me" ? options.getNickname() : f.assignee,
        project: f.project, color: f.color, blocked: f.blocked, overdue: f.overdue === true,
      };
    }
    function requestProjects({ force = false } = {}) {
      if (!options.isReady()) return;
      const roomId = 0n;
      if (!force && projectRoom === roomId) return;
      if (projectRequest) {
        if (!force) { projectRequest.refreshAfter = true; return; }
        clearTimeout(projectRequest.timer);
      }
      projectRoom = roomId;
      const correlationId = options.nextId();
      const buffer = window.NRCTaskWire.encodeListTaskProjects(correlationId);
      const timer = setTimeout(() => {
        if (projectRequest?.correlationId !== correlationId) return;
        const refreshAfter = projectRequest.refreshAfter;
        projectRequest = null; projectRoom = null;
        options.onMetadataError?.();
        if (refreshAfter) requestProjects();
      }, 15000);
      projectRequest = { roomId, correlationId, values: [], timer, refreshAfter: false };
      options.send(buffer, correlationId);
    }
    function loadMore() {
      if (pending || !options.isReady() || !state.query || (state.mode === "results" && !state.hasMore)) return;
      const target = state;
      const correlationId = options.nextId();
      const timer = setTimeout(() => {
        if (pending?.correlationId !== correlationId) return;
        pending = null; target.mode = "error"; notify();
      }, 15000);
      pending = { correlationId, target, timer, readVersion: options.readVersion?.() };
      state.mode = "loading";
      options.send(encodeTaskQuery(state.query, state.cursor, correlationId), correlationId);
      notify();
    }
    function update({ force = false, discardPrevious = false } = {}) {
      if (options.onProjects) requestProjects();
      requestAssignees({ force });
      if (options.getFilters().search || !options.isReady()) {
        clearTimeout(refreshTimer);
        cancelPage(); signature = null;
        if (state.mode === "idle") return;
        state = { mode: "idle", roomId: null, tasks: new Map(), hasMore: false, total: 0 };
        notify(); return;
      }
      const query = currentQuery();
      const nextSignature = JSON.stringify(query);
      if (!force && signature === nextSignature) return;
      clearTimeout(refreshTimer);
      cancelPage(); signature = nextSignature;
      query.overdueBefore = query.overdue ? BigInt(Date.now()) * 1000000n : 0n;
      state = { mode: "loading", roomId: BigInt(query.roomId), query, discardPrevious, tasks: new Map(), cursor: null, hasMore: true, total: 0 };
      loadMore();
    }
    function afterMutation(roomId) {
      if (BigInt(roomId) !== 0n) return;
      // Invalidate immediately: an intervening filter/search update may consume
      // this refresh before the debounce expires, but must not discard it.
      projectRoom = null;
      assignees = null;
      if (assigneeRequest) clearTimeout(assigneeRequest.timer);
      assigneeRequest = null;
      signature = null;
      clearTimeout(refreshTimer);
      refreshTimer = setTimeout(() => update({ discardPrevious: true }), 100);
    }
    function handlePage(view) {
      const page = window.NRCFrames.decodeTaskQueryPage(view);
      const correlationId = page.correlationId;
      const request = pageRequests.get(correlationId);
      if (!request && (!pending || pending.correlationId !== correlationId)) return;
      const roomId = page.convId;
      if (roomId !== (request ? 0n : pending.target.roomId)) return;
      const target = request ? { tasks: new Map() } : pending.target;
      const readVersion = (request ?? pending).readVersion;
      if (request) { clearTimeout(request.timer); pageRequests.delete(correlationId); }
      else cancelPage();
      if (!page.success) {
        if (request) { request.reject(new Error(page.error || "Task query failed")); return; }
        target.mode = "error"; target.error = page.error; notify(); return;
      }
      // Membership, ordering, totals and the continuation cursor belong to one
      // server snapshot. Re-read it if a task changed while the query ran.
      if (readVersion !== options.readVersion?.()) {
        if (!request) update({ force: true, discardPrevious: true });
        else if (request.retry) request.resolve(requestPage(request.query, request.cursor, false));
        else request.reject(new Error("Task page changed during reload"));
        return;
      }
      const mask = (request?.query ?? target.query).statusMask;
      const tasks = options.mergeRead?.(roomId, page.tasks, readVersion, mask) ?? page.tasks;
      const total = Math.max(0, page.totalCount - (page.tasks.length - tasks.length));
      for (const task of tasks) target.tasks.set(task.id, task);
      options.cacheTasks(roomId, tasks, { scopedPage: Boolean(request) });
      Object.assign(target, {
        mode: "results",
        discardPrevious: false,
        hasMore: page.hasMore,
        total,
        cursor: {
          number: page.nextCursorNumber,
          text: page.nextCursorText,
          taskId: page.nextCursorTaskId,
        },
      });
      if (request) { request.resolve({ tasks, hasMore: page.hasMore, total, cursor: target.cursor }); return; }
      notify();
    }
    function handleProjects(view) {
      if (!projectRequest) return;
      const page = window.NRCFrames.decodeStringList(view);
      const correlationId = page.correlationId;
      const roomId = page.convId;
      if (projectRequest.correlationId !== correlationId || projectRequest.roomId !== roomId) return;
      projectRequest.values.push(...page.values);
      if (page.hasMore) return;
      clearTimeout(projectRequest.timer);
      const refreshAfter = projectRequest.refreshAfter;
      projects.set(roomId, projectRequest.values);
      projectRequest = null;
      options.onProjects?.();
      if (refreshAfter) requestProjects();
    }
    function requestAssignees({ force = false } = {}) {
      if (!options.onAssignees || !options.isReady() || (!force && (assignees !== null || assigneeRequest))) return;
      if (assigneeRequest) clearTimeout(assigneeRequest.timer);
      const correlationId = options.nextId();
      const buffer = window.NRCTaskWire.encodeListTaskAssignees(correlationId);
      const timer = setTimeout(() => { assigneeRequest = null; options.onMetadataError?.(); }, 15000);
      assigneeRequest = { correlationId, values: [], timer };
      options.send(buffer, correlationId);
    }
    function handleAssignees(view) {
      const page = window.NRCFrames.decodeStringList(view);
      if (!assigneeRequest || page.convId !== 0n || page.correlationId !== assigneeRequest.correlationId) return;
      assigneeRequest.values.push(...page.values);
      if (page.hasMore) return;
      assignees = assigneeRequest.values;
      clearTimeout(assigneeRequest.timer); assigneeRequest = null;
      options.onAssignees();
    }
    function handleError(originOpcode, correlationId) {
      if (originOpcode === 29 && projectRequest && projectRequest.correlationId === correlationId) {
        clearTimeout(projectRequest.timer);
        const refreshAfter = projectRequest.refreshAfter;
        projectRequest = null; projectRoom = null;
        options.onMetadataError?.();
        if (refreshAfter) requestProjects();
        return true;
      }
      if (originOpcode === 57 && assigneeRequest && assigneeRequest.correlationId === correlationId) {
        clearTimeout(assigneeRequest.timer);
        assigneeRequest = null;
        options.onMetadataError?.();
        return true;
      }
      return false;
    }
    function disconnect() {
      for (const request of pageRequests.values()) {
        clearTimeout(request.timer); request.reject(new Error("Task query reset"));
      }
      pageRequests.clear();
      if (assigneeRequest) clearTimeout(assigneeRequest.timer);
      assigneeRequest = null; assignees = null;
      if (projectRequest) clearTimeout(projectRequest.timer);
      projectRoom = null;
      clearTimeout(refreshTimer); cancelPage(); projectRequest = null; projects.clear(); signature = null;
      state = { mode: "idle", roomId: null, tasks: new Map(), hasMore: false, total: 0 };
    }
    return { update, loadMore, requestPage, afterMutation, handlePage, handleProjects, handleAssignees, handleError, disconnect,
      requestProjects,
      requestMetadata: () => { requestProjects({ force: true }); requestAssignees({ force: true }); },
      getAssignees: () => assignees || [],
      getState: () => state, getProjects: (roomId) => projects.get(BigInt(roomId)) };
  }

  window.createTaskQueryController = createTaskQueryController;
  window.encodeTaskQuery = encodeTaskQuery;
  window.NRCTaskQuery = createTaskQueryController({
    getRoomId: () => currentRoomId,
    getFilters: () => TaskViewState.filters,
    getSort: () => ({ column: TaskViewState.sortColumn, direction: TaskViewState.sortDirection }),
    getNickname: () => myNickname,
    isReady: () => typeof serverReady !== "undefined" && serverReady && ws?.readyState === WebSocket.OPEN,
    nextId: () => getRpcCorrelationId(),
    send: (buffer, id) => sendPacket(buffer, id),
    readVersion: () => taskMutationSequence,
    mergeRead: (roomId, tasks, version, statusMask) => {
      if (!roomTasks.has(roomId)) roomTasks.set(roomId, new Map());
      // A live move keeps the new body in the cache, even when it no longer
      // belongs to the status window that produced this page.
      return tasks.map(task => mergeTaskRead(roomTasks.get(roomId), task, version))
        .filter(task => task && (statusMask & (1 << task.status)) !== 0);
    },
    cacheTasks: (roomId, tasks, { scopedPage = false } = {}) => {
      // A slice reading its own page is not a mutation. Invalidating slices
      // here would request another page forever and discard LOAD MORE results.
      if (scopedPage) taskListDirty = true;
      else invalidateTaskList(roomId);
    },
    onProjects: () => { populateProjectFilter(); window.NRCSlices?.syncProjectFilter(); },
    onAssignees: () => populateAssigneeFilter(),
    onChange: () => {
      invalidateTaskList(0n);
      if (window.NRCTasks?.isKanbanVisible?.()) renderCurrentTaskView();
    },
  });
})();
