// =============================================================================
// NRC SLICE VIEW
// =============================================================================
// A slice is an explicit work stream: an asset of type `AssetType.Slice` whose
// members are the tasks, notes, files, tickets and review forms linked with a `member-of` edge.
//
// This module derives nothing. The server lists the records and folds each one's
// counters from its membership edges, so the register, the record and the CLI
// read one definition of membership and cannot disagree.
//
// Membership is an edge, which is what lets a slice span projects and lets one
// task belong to more than one slice. Closure is an act by the owner, not a
// consequence of the members reaching Done.
(function () {
  const LIST_TASK_SLICES = 56;
  const SLICE_ASSET_TYPE = 11;
  const SLICE_GROUP_ASSET_TYPE = 20;
  const NOTE_ASSET_TYPE = 5;
  const FILE_ASSET_TYPE = 3;
  const TICKET_ASSET_TYPE = 13;
  const REVIEW_FORM_ASSET_TYPE = 18;

  const MAX_PROJECT_LENGTH = 128;
  const MAX_OWNER_LENGTH = 32;
  const MAX_OUTCOME_LENGTH = 2048;
  const REQUEST_TIMEOUT_MS = 15000;
  const MEMBER_PAGE_LIMIT = 200;
  // The register draws a page at a time: a workspace may hold more work streams
  // than one frame carries, and closed slices pile up. The next page is asked for
  // as the reader reaches the end of the drawn rows.
  const PAGE_SIZE = 100;
  const LOAD_MORE_MARGIN = 400;

  const REGISTER_STALE_HOURS = 168; // one week

  const STATUS_LABEL = { backlog: "BACKLOG", todo: "TODO", inprogress: "IN PROGRESS", done: "DONE" };
  // The register's bar reads the counters in the order the record's legend names
  // them. Each pair is the mark's class suffix and the counter it draws.
  const SHAPE_SEGMENTS = [
    ["backlog", "backlog"],
    ["todo", "todo"],
    ["inprogress", "inProgress"],
    ["done", "done"],
  ];
  const FLAG_CLOSED = 1;

  const encoder = new TextEncoder();
  const decoder = new TextDecoder("utf-8", { ignoreBOM: true });
  const loadingIndicator = window.createLoadingIndicator(render);

  // Entity and relation kinds come from the edge module, so a slice and a link
  // cannot disagree about what a task or a member-of edge is.
  const edgeTargets = () => window.NRCEdges.TargetType;
  const edgeRelations = () => window.NRCEdges.RelationType;

  const state = {
    roomId: 0n,
    mode: "idle", // idle | loading | ready | error
    error: "",
    slices: [],
    // How many slices the filters match, and where the next page continues. The
    // register draws the pages it has asked for and says how many of the listing's
    // slices those are.
    total: 0,
    hasMore: false,
    cursor: null,
    loadingMore: false,
    pageError: "",
    assignedTasks: 0,
    unassignedTasks: 0,
    includeClosed: false,
    // The filters the register asks the server with. They survive no reload, like
    // the other registers' filters.
    filters: { owner: null, query: "", project: "", group: "" },
    selected: null,
    // The slice the detail on screen belongs to. A refresh of the same slice
    // keeps what is already shown instead of blanking it.
    detailSliceId: null,
    detail: { mode: "idle", error: "" },
    members: { mode: "idle", tasks: [] },
    notes: { mode: "idle", assets: [] },
    files: { mode: "idle", assets: [] },
    tickets: { mode: "idle", assets: [] },
    reviews: { mode: "idle", assets: [] },
    createOpen: false,
    writeError: "",
    refreshError: "",
    writePending: false,
    generation: 0,
  };

  let pendingList = null;
  let groups = new Map();
  let groupLoad = null;
  let groupError = "";
  let groupPending = false;
  let groupMenu = "";
  const collapsedGroups = new Set();
  let listRefreshTimer = null;
  // What the last listing carried. A derived view that asks for the list is
  // answered with the same list, so the announcement below has to be about a
  // change or it would have that view ask again, forever.
  let listSignature = null;
  let detailGeneration = 0;
  let taskSort = "createdAt";
  let detailLoading = false;
  let recordRefreshRequired = false;
  let selectionGeneration = 0;
  let selectionLookup = null;
  let summaryMembership = null;
  let explicitSelection = false;
  // A dirty record can outlive its filtered register row.
  let retainedSlice = null;
  // Fresh register and direct-link reads return new summary objects.
  const staleSummaries = new WeakSet();
  let inspectorRecord = null;
  let recordHome = null;
  // What the record's fields were last painted with, so a later render can tell
  // the reader's text from the record's own value.
  let paintedFields = null;
  // The member table the reader is in: the `data-member-open` value of the member
  // last opened or focused, and the slice it belongs to. A click on a member row
  // leaves focus on the record itself, so an arrow key that arrives there has to
  // read this instead of the focused node. Keying it by slice means a record for
  // another slice simply has no member table to walk yet.
  let activeMember = null;

  function escape(value) {
    return String(value ?? "").replace(/[&<>"']/g, (character) => (
      { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[character]
    ));
  }

  function updateHtml(container, markup, { preserveSections = false } = {}) {
    if (!container || container.nrcMarkup === markup) return;
    // A record refresh changes individual sections, not the whole document.
    // Compare against the last paint (not live form values or menu attributes),
    // so untouched fields and member tables retain their nodes and focus.
    if (preserveSections && container.children?.length && container.nrcMarkup) {
      const previous = document.createElement("template");
      const next = document.createElement("template");
      previous.innerHTML = container.nrcMarkup;
      next.innerHTML = markup;
      const before = [...previous.content.children];
      const after = [...next.content.children];
      if (before.length === after.length && before.length === container.children.length &&
          before.every((section, index) => section.tagName === after[index].tagName)) {
        before.forEach((section, index) => {
          if (section.outerHTML === after[index].outerHTML) return;
          const current = container.children[index];
          current.nrcMarkup = section.innerHTML;
          updateHtml(current, after[index].innerHTML);
          for (const attribute of [...current.attributes]) {
            if (!after[index].hasAttribute(attribute.name)) current.removeAttribute(attribute.name);
          }
          for (const attribute of after[index].attributes) current.setAttribute(attribute.name, attribute.value);
        });
        container.nrcMarkup = markup;
        return;
      }
    }
    // A container that is rebuilt takes the status menu its row opened with it,
    // and the menu closes while its anchor is still inside: a menu in another
    // table is not this render's business.
    window.NRCTasks?.closeStatusMenuFor?.(container);
    const focused = document.activeElement;
    // A member row is the click target and its opener is what the keyboard
    // reaches, so focus is restored through the opener's own attribute: the row
    // carries the identity but is not focusable. The status token is its own
    // control, so it carries its member's identity the same way.
    const key = focused && container.contains(focused) ?
      ["id", "data-slice-id", "data-member-open", "data-member-status"].find((name) => focused.hasAttribute(name)) : null;
    const value = key && focused.getAttribute(key);
    container.innerHTML = markup;
    container.nrcMarkup = markup;
    if (key) container.querySelector(`[${key}="${CSS.escape(value)}"]`)?.focus({ preventScroll: true });
  }

  function connected() {
    return typeof serverReady !== "undefined" && serverReady && ws?.readyState === WebSocket.OPEN;
  }

  function identity() {
    return typeof myNickname === "string" ? myNickname : "";
  }

  function active() {
    return window.NRCViewManager?.getActiveView() === "kanban" && TaskViewState.grouping === "slices";
  }

  // ---------------------------------------------------------------------------
  // Slice readings
  // ---------------------------------------------------------------------------

  function isClosed(slice) {
    return (slice.flags & FLAG_CLOSED) !== 0;
  }

  function openCount(slice) {
    return slice.backlog + slice.todo + slice.inProgress;
  }

  function taskCount(slice) {
    return slice.backlog + slice.todo + slice.inProgress + slice.done;
  }

  // Only tasks contribute to status shares; MEM also includes other members.
  function memberCount(slice) {
    return taskCount(slice) + slice.notes + slice.files + (slice.tickets ?? 0) + (slice.reviews ?? 0);
  }

  function ageHours(timestamp) {
    if (!timestamp || timestamp <= 0n) return null;
    return Number(BigInt(Date.now()) * 1000000n - timestamp) / 3.6e12;
  }

  function formatAge(timestamp) {
    const hours = ageHours(timestamp);
    if (hours === null) return "—";
    if (hours < 1) return `${Math.max(1, Math.round(hours * 60))}M`;
    if (hours < 24) return `${Math.round(hours)}H`;
    return `${Math.round(hours / 24)}D`;
  }

  function oldestOpenAge(timestamp) {
    const hours = ageHours(timestamp);
    if (hours === null || !Number.isFinite(hours) || hours < 0) return null;
    const [value, unit] = hours < 1 ? [Math.max(1, Math.round(hours * 60)), "MIN"] :
      hours < 24 ? [Math.round(hours), "HR"] : [Math.round(hours / 24), "DAY"];
    return `${value} ${unit}${value === 1 || unit === "MIN" || unit === "HR" ? "" : "S"} AGO`;
  }

  // Both views cover all tasks, regardless of member count. Blocked overlaps
  // task statuses: the register names it in text; the record gives it a separate
  // track, never a fifth segment in the status distribution.
  function renderShape(slice, { wide = false } = {}) {
    const tasks = taskCount(slice);
    // A blocked count cannot name the member it belongs to, so it is drawn as a
    // share of the task members and can never exceed them.
    const blocked = tasks ? Math.min(slice.blocked, tasks) : 0;
    const segment = (status, count) => count ?
      `<span class="slice-bar-seg slice-bar-seg--${status}" style="--slice-share:${count}" title="${STATUS_LABEL[status] ?? status.toUpperCase()} · ${count}"><span class="slice-bar-count" data-digits="${String(count).length}">${count}</span></span>` : "";
    const bar = tasks ?
      `<div class="slice-bar">${SHAPE_SEGMENTS.map(([status, counter]) => segment(status, slice[counter])).join("")}</div>` :
      // A slice that carries no task members has no share to draw. The band stays
      // so the register keeps its rhythm and says so instead of showing nothing.
      `<div class="slice-bar slice-bar--empty"></div>`;
    const summary = SHAPE_SEGMENTS.map(([status, counter]) => `${status.toUpperCase()}: ${slice[counter]}`).join(", ");
    const shape = `<div class="slice-bar-group${wide ? " slice-bar-group--wide" : ""}" role="img" aria-label="${summary}" title="${summary}">${bar}</div>`;
    if (!wide) return shape;

    const facts = [
      ["TASKS", tasks, false],
      ["OPEN", openCount(slice), false],
      ["BLOCKED", slice.blocked, slice.blocked > 0],
      ...(oldestOpenAge(slice.oldestActiveAt) ? [["OLDEST OPEN", oldestOpenAge(slice.oldestActiveAt), false]] : []),
    ];
    const legend = SHAPE_SEGMENTS.map(([status, counter]) => {
      const percentage = tasks ? Math.round(slice[counter] * 1000 / tasks) / 10 : 0;
      const share = slice[counter] && tasks && percentage === 0 ? "&lt;0.1" :
        percentage === 100 && slice[counter] < tasks ? "&gt;99.9" : percentage;
      return `<span><i class="slice-bar-seg--${status}" aria-hidden="true"></i>${STATUS_LABEL[status]} ${share}%</span>`;
    }).join("");
    const blockedSummary = `BLOCKED ${blocked} / ${tasks} · INCLUDED IN TASK STATUSES`;
    const blockedBar = tasks ? `<div class="slice-blocked-summary">
      <span class="slice-note">BLOCKED ${blocked} / ${tasks}</span>
      <div class="slice-bar slice-bar--blocked" role="img" aria-label="${blockedSummary}" title="${blockedSummary}">
        ${blocked ? `<span class="slice-bar-seg slice-bar-seg--blocked" style="--slice-share:${blocked}"></span>` : ""}<span class="slice-bar-track" style="--slice-share:${tasks - blocked}"></span>
      </div>
      <div class="slice-status-legend"><span>${blocked ? '<i class="slice-bar-seg--blocked" aria-hidden="true"></i>' : ""}INCLUDED IN TASK STATUSES</span></div>
    </div>` : "";
    return `<div class="slice-status-summary">
      <dl class="slice-facts">${facts.map(([label, value, alert]) =>
        `<div><dt>${label}</dt><dd class="${alert ? "slice-alert" : ""}">${escape(value)}</dd></div>`).join("")}</dl>
      ${tasks ? shape : `<div><span class="slice-note">NO TASK MEMBERS</span>${shape}</div>`}
      <div class="slice-status-legend">${legend}</div>
    </div>${blockedBar}`;
  }

  // Keep owner, exceptional state and movement on one compact metadata row,
  // without repeating the task counters already shown in the bar.
  function metaLine(slice) {
    const parts = [escape(slice.owner || "UNASSIGNED")];
    if (slice.blocked) parts.push(`<span class="slice-alert">${slice.blocked} BLOCKED</span>`);
    const idleHours = ageHours(slice.lastMovedAt);
    if (idleHours !== null) {
      parts.push(`<span class="${idleHours >= REGISTER_STALE_HOURS ? "slice-cold" : ""}">MOVED ${formatAge(slice.lastMovedAt)}</span>`);
    }
    if (isClosed(slice)) parts.push("CLOSED");
    return parts.join(" · ");
  }

  // ---------------------------------------------------------------------------
  // Filters
  // ---------------------------------------------------------------------------
  //
  // A register of every work stream grows past what a reader can scan, and the
  // first question a reader asks of it is whose work a row is. So the owner is
  // the filter the register leads with, and the name query is the second: a slice
  // is addressed by its name, and nothing else in the listing is text.
  //
  // The filters are the server's, the way the task query filters tasks: a page
  // carries only what matches, and the register keeps asking for pages as the
  // reader walks it. Nothing is derived here, so a filtered listing is complete
  // rather than a narrowing of the window that happened to be loaded. MY SLICES is
  // resolved into the reader's own name, exactly as MY TASKS resolves the
  // assignee, so a request carries a name and never an identity.

  const OWNER_MINE = "me";
  const OWNER_UNASSIGNED = "unassigned";

  function queryText() {
    return state.filters.query.trim();
  }

  function filterActive() {
    return state.filters.owner !== null || queryText() !== "" || !!state.filters.project || !!state.filters.group;
  }

  // The owner a filter names: MY SLICES is the reader's own name, UNASSIGNED is the
  // empty one, and a name filter is one owner.
  function ownerName(owner) {
    if (owner === OWNER_MINE) return identity();
    if (owner === OWNER_UNASSIGNED) return "";
    return owner ?? "";
  }

  function ownerFilter() {
    return ownerName(state.filters.owner);
  }

  // Workspace-wide indexed owners, independent of register pages and filters.
  let completeOwners = [];
  let ownerGeneration = 0;
  let ownerError = "";
  let ownerOptions = null;

  let noteProjects = [];
  let projectOptions = null;
  let projectError = "";

  function syncProjectFilter() {
    const select = document.getElementById("sliceProjectFilter");
    if (!select) return;
    const projects = new Set([...noteProjects, ...(window.NRCTaskQuery?.getProjects?.(0n) || [])]);
    if (state.filters.project) projects.add(state.filters.project);
    const listed = [...projects].filter(Boolean).sort();
    const signature = JSON.stringify(listed);
    if (signature !== projectOptions) {
      projectOptions = signature;
      select.innerHTML = '<option value="">ALL</option>' +
        listed.map(project => `<option value="${escape(project)}">${escape(project)}</option>`).join("");
    }
    select.value = state.filters.project || "";
  }

  function syncOwnerFilter() {
    const select = document.getElementById("sliceOwnerFilter");
    if (!select) return;
    const me = identity();
    const owners = new Set(completeOwners.filter(owner => owner && owner !== me));
    const current = state.filters.owner;
    if (current !== null && current !== OWNER_MINE && current !== OWNER_UNASSIGNED) owners.add(current);
    const listed = Array.from(owners).sort().map(owner => `<option value="${escape(owner)}">${escape(window.NRCTasks?.personLabel?.(owner) ?? owner)}</option>`).join("");
    // The option set is rebuilt only when it changes: a refresh must not replace
    // the dropdown the reader has open.
    if (listed !== ownerOptions) {
      ownerOptions = listed;
      select.innerHTML = `<option value="">ALL</option>` +
        `<option value="${OWNER_MINE}">MY SLICES</option>` +
        `<option value="${OWNER_UNASSIGNED}">UNASSIGNED</option>` +
        listed;
    }
    const value = state.filters.owner ?? "";
    if (select.value !== value) select.value = value;
  }

  // The controls are painted from the state, so a filter that was dropped — by
  // RESET, or by creating a slice — is visible in the register as well as in the
  // rows. The query keeps the reader's own text, so a render cannot take the
  // space that was just typed.
  function syncFilterControls() {
    syncOwnerFilter();
    syncProjectFilter();
    const group = document.getElementById("sliceGroupFilter");
    if (group) {
      const options = '<option value="">ALL</option>' + groupOptions();
      if (group.dataset.options !== options) {
        group.dataset.options = options;
        group.innerHTML = options;
      }
      group.value = state.filters.group || "";
    }
    const query = document.getElementById("sliceQuery");
    if (query && query.value !== state.filters.query) query.value = state.filters.query;
  }

  // A filter change asks the server for the listing again: the page the reader is
  // looking at was folded for the filter it was asked with.
  function setOwnerFilter(owner) {
    const next = owner ? String(owner) : null;
    if (state.filters.owner === next) return Promise.resolve(false);
    explicitSelection = false;
    state.filters.owner = next;
    syncFilterControls();
    return requestList({ force: true });
  }

  function setQuery(query) {
    const next = String(query ?? "");
    if (state.filters.query === next) return Promise.resolve(false);
    explicitSelection = false;
    state.filters.query = next;
    syncFilterControls();
    return requestList({ force: true });
  }

  function resetFilters() {
    if (!filterActive()) return Promise.resolve(false);
    explicitSelection = false;
    state.filters = { owner: null, query: "", project: "", group: "" };
    syncFilterControls();
    return requestList({ force: true });
  }

  function setProjectFilter(project) {
    const next = String(project || "");
    if (state.filters.project === next) return Promise.resolve(false);
    explicitSelection = false;
    state.filters.project = next;
    syncFilterControls();
    return requestList({ force: true });
  }

  // ---------------------------------------------------------------------------
  // Wire
  // ---------------------------------------------------------------------------

  // One page of a listing is one request. The cursor is the last slice of the
  // previous page, carried in the register's own order, so a continued listing asks
  // where the previous page stopped.
  function encodeListRequest(correlationId, cursor, filters, includeClosed) {
    const ownerBytes = encoder.encode(ownerName(filters.owner));
    const nameBytes = encoder.encode(String(filters.query ?? "").trim());
    const projectBytes = encoder.encode(filters.project || "");
    const hasName = nameBytes.length > 0;
    // opcode, conv id, the two flags, the owner and its length, the name flag and
    // its length, the page bound, the cursor flag, the correlation id, the
    // project and its length, and the review counts opt-in.
    const group = filters.group || "";
    const buffer = new ArrayBuffer(27 + ownerBytes.length + nameBytes.length + (cursor ? 17 : 0) + projectBytes.length + (group ? 8 : 0));
    const view = new DataView(buffer);
    view.setUint16(0, LIST_TASK_SLICES, false);
    view.setBigUint64(2, state.roomId, false);
    view.setUint8(10, includeClosed ? 1 : 0);
    view.setUint8(11, filters.owner !== null && filters.owner !== undefined ? 1 : 0);
    view.setUint16(12, ownerBytes.length, false);
    let offset = 14;
    new Uint8Array(buffer, offset, ownerBytes.length).set(ownerBytes);
    offset += ownerBytes.length;
    view.setUint8(offset, hasName ? 1 : 0);
    offset += 1;
    view.setUint16(offset, nameBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, nameBytes.length).set(nameBytes);
    offset += nameBytes.length;
    view.setUint16(offset, PAGE_SIZE, false);
    offset += 2;
    view.setUint8(offset, cursor ? 1 : 0);
    offset += 1;
    if (cursor) {
      view.setUint8(offset, cursor.closed ? 1 : 0);
      offset += 1;
      view.setBigInt64(offset, BigInt(cursor.sortAt), false);
      offset += 8;
      view.setBigUint64(offset, BigInt(cursor.sliceId), false);
      offset += 8;
    }
    view.setUint32(offset, correlationId, false);
    offset += 4;
    view.setUint16(offset, projectBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, projectBytes.length).set(projectBytes);
    offset += projectBytes.length;
    view.setUint8(offset++, group ? 7 : 3);
    if (group) view.setBigUint64(offset, BigInt(group), false);
    return buffer;
  }

  // requestPage asks for one page: the first when the cursor is null, the next one
  // when it is not. A page that continues a listing keeps what is on screen and
  // says it is loading; a page that starts one replaces the listing when it lands.
  // The returned promise settles when the page arrived or failed, so a caller that
  // walks pages (the CLI's sibling here is the attention register) can wait.
  function requestPage(cursor) {
    if (!connected()) {
      state.mode = state.slices.length ? state.mode : "idle";
      return Promise.resolve(false);
    }
    if (pendingList) return Promise.resolve(false);
    const name = queryText();
    if (name && [...name].length < 3) {
      // A background refresh must keep explicitly opened records and drafts.
      retainedSlice = recordDirty() || explicitSelection ? selectedSlice() : null;
      if (!retainedSlice) state.selected = null;
      state.mode = "error";
      state.error = "ENTER AT LEAST 3 CHARACTERS TO SEARCH";
      state.slices = [];
      state.total = 0;
      state.assignedTasks = 0;
      state.unassignedTasks = 0;
      state.hasMore = false;
      state.cursor = null;
      if (retainedSlice && recordRefreshRequired && !detailLoading) loadDetail();
      else render();
      return Promise.resolve(false);
    }
    const correlationId = window.NRCAssets.generateCorrelationId();
    const timer = setTimeout(() => {
      if (pendingList?.correlationId !== correlationId) return;
      const request = pendingList;
      pendingList = null;
      state.loadingMore = false;
      if (request.cursor === null) {
        state.mode = "error";
        state.error = "Slice listing timed out";
      } else {
        state.pageError = "The next page did not arrive. Scroll to ask again.";
      }
      request.settle?.(false);
      render();
    }, REQUEST_TIMEOUT_MS);
    let settle = null;
    const settled = new Promise((resolve) => { settle = resolve; });
    pendingList = { correlationId, timer, cursor, slices: [], settle };
    if (cursor === null) {
      state.mode = "loading";
      state.error = "";
      state.pageError = "";
    } else {
      state.loadingMore = true;
      state.pageError = "";
    }
    sendPacket(encodeListRequest(correlationId, cursor, state.filters, state.includeClosed), correlationId);
    render();
    return settled;
  }

  function requestList({ force = false } = {}) {
    loadGroups();
    const scope = ++ownerGeneration;
    window.NRCTaskQuery?.requestProjects?.();
    window.NRCAssets.sendListNoteProjects?.(0n, {
      onSuccess: ({ projects }) => {
        if (scope !== ownerGeneration) return;
        noteProjects = projects; projectError = ""; syncProjectFilter(); render();
      },
      onError: ({ message }) => {
        if (scope !== ownerGeneration) return;
        projectError = `PROJECT LIST FAILED · ${message}`; render();
      },
    });
    window.NRCAssets.requestPersonList(65, { isCancelled: () => scope !== ownerGeneration }).then(values => {
      if (scope !== ownerGeneration) return;
      completeOwners = values; ownerError = ""; syncOwnerFilter(); render();
    }).catch(error => {
      if (scope !== ownerGeneration) return;
      ownerError = `OWNER LIST FAILED · ${error.message}`; render();
    });
    if (pendingList) {
      if (!force) return Promise.resolve(false);
      clearTimeout(pendingList.timer);
      pendingList.settle?.(false);
      pendingList = null;
      state.loadingMore = false;
    }
    return requestPage(null);
  }

  function loadGroups() {
    if (groupLoad || !connected() || !document.getElementById("sliceGroupFilter")) return;
    const request = Promise.resolve().then(() => window.NRCAssets.requestAllAssets(0n, SLICE_GROUP_ASSET_TYPE, { isCancelled: () => groupLoad !== request }));
    groupLoad = request;
    request.then(({ assets }) => {
      if (groupLoad !== request) return;
      groups = new Map(assets.map(asset => [String(asset.assetId), asset.preview]));
      groupError = "";
      if (state.filters.group && state.filters.group !== "0" && !groups.has(state.filters.group)) {
        state.filters.group = "";
        invalidate({ debounce: false });
      }
      render();
    }).catch(error => {
      if (groupLoad !== request || !connected()) return;
      groupError = `GROUP LIST FAILED · ${error.message}`;
      render();
    }).finally(() => { if (groupLoad === request) groupLoad = null; });
  }

  function sortedGroups() {
    return [...groups].sort((a, b) => a[1].localeCompare(b[1]) || a[0].localeCompare(b[0]));
  }

  function groupOptions(selected = "0") {
    return '<option value="0">UNGROUPED</option>' + sortedGroups().map(([id, name]) =>
      `<option value="${id}" ${id === selected ? "selected" : ""}>${escape(name)}</option>`).join("");
  }

  async function mutateGroup(action, id) {
    if (groupPending) return;
    if (!connected()) { groupError = "OFFLINE — reconnect before changing a group."; render(); return; }
    const current = groups.get(id);
    let name;
    if (action !== "dissolve-group") {
      const entered = await window.NRCDialog.prompt("Group name:", { title: current ? "RENAME GROUP" : "NEW GROUP", initialValue: current ?? "" });
      if (entered == null) return;
      name = entered.trim();
      if (!name || encoder.encode(name).length > MAX_PROJECT_LENGTH) {
        groupError = `Group name must be 1–${MAX_PROJECT_LENGTH} bytes.`; render(); return;
      }
    } else if (!await window.NRCDialog.confirm(`Dissolve ${current}? Its slices and all their members are kept.`, { title: "DISSOLVE GROUP", confirmLabel: "Dissolve group" })) return;
    groupMenu = "";
    groupError = "";
    groupPending = true;
    const options = {
      onSuccess: () => { groupPending = false; render(); },
      onError: detail => { groupPending = false; groupError = detail?.message || "Group update failed"; render(); },
    };
    const sent = action === "new-group" ? window.NRCAssets.sendCreateAsset(0n, SLICE_GROUP_ASSET_TYPE, 0, 0n, name, "", 0, options)
      : action === "rename-group" ? window.NRCAssets.sendUpdateAsset(0n, BigInt(id), name, "", SLICE_GROUP_ASSET_TYPE, 0, options)
      : window.NRCAssets.sendDeleteAsset(0n, BigInt(id), options);
    if (sent == null) options.onError({ message: "Group update was not sent." });
    render();
  }

  // loadMore asks for the next page. A page is only asked for when the server said
  // there is one, so the register never invents a request.
  function loadMore() {
    if (!state.hasMore || !state.cursor || pendingList) return Promise.resolve(false);
    return requestPage(state.cursor);
  }

  // loadMoreNearEnd asks for the next page as the reader reaches the end of the
  // register, which is how the task list and the note list fill themselves too.
  function loadMoreNearEnd() {
    if (!state.hasMore || !state.cursor || pendingList) return;
    const register = document.querySelector?.("#sliceView .slice-register") ?? null;
    if (!register || register.clientHeight <= 0) return;
    const remaining = register.scrollHeight - register.scrollTop - register.clientHeight;
    if (remaining <= LOAD_MORE_MARGIN) loadMore();
  }

  // afterRender lets the register fill its viewport without a scroll event: a page
  // that does not reach the bottom leaves nothing to scroll.
  function afterRender(callback) {
    if (typeof requestAnimationFrame === "function") requestAnimationFrame(callback);
    else setTimeout(callback, 0);
  }

  function invalidateSummary(affects) {
    const selected = selectedSlice();
    const affected = selected != null && affects(selected.sliceId);
    if (affected) staleSummaries.add(selected);
    if (selectionLookup?.generation === selectionGeneration && affects(selectionLookup.id)) {
      selectionLookup.stale = true;
    }
    return affected;
  }

  function invalidateMemberSummary(type, memberId, { deleted = false } = {}) {
    const key = `${type}:${memberId}`;
    const affected = invalidateSummary(id => {
      // A deleted member may already be absent from an outstanding edge page.
      // Until we have a confirmed membership list, absence cannot clear it.
      if (summaryMembership?.id !== id || !summaryMembership.refs) return deleted;
      return summaryMembership.refs.some(ref => ref.type === type && ref.id === memberId);
    });
    const selected = selectedSlice();
    if (!deleted && selected && summaryMembership?.id === selected.sliceId && !summaryMembership.refs) {
      summaryMembership.changes.add(key);
    }
    if (!deleted && selectionLookup?.generation === selectionGeneration &&
        (summaryMembership?.id !== selectionLookup.id || !summaryMembership.refs)) {
      selectionLookup.changes.add(key);
    }
    return affected;
  }

  function invalidate({ debounce = true } = {}) {
    window.NRCOverview?.refreshSoon();
    clearTimeout(listRefreshTimer);
    if (!debounce) {
      requestList({ force: true });
      return;
    }
    listRefreshTimer = setTimeout(() => requestList({ force: true }), 120);
  }

  // ---------------------------------------------------------------------------
  // Headless reads
  // ---------------------------------------------------------------------------
  //
  // The register draws the pages the reader has scrolled to; a derived view (the
  // attention register) needs the whole listing of one filter instead, because a
  // count folded from a window is a statement about the window and not about the
  // work. So a derived view gets its own read: the same request, its own
  // correlation id, every page walked to the end, and nothing of the register's
  // window, filter or selection touched.

  // A walk is bounded so a listing that never ends cannot spin the client. The cap
  // is far above what one reader owns.
  const MAX_READ_PAGES = 50;

  const headlessReads = new Map();

  function readPage(filters, cursor) {
    if (!connected()) return Promise.resolve(null);
    const correlationId = window.NRCAssets.generateCorrelationId();
    return new Promise((resolve) => {
      const read = { filters, cursor, resolve, timer: null };
      read.timer = setTimeout(() => {
        if (headlessReads.get(correlationId) !== read) return;
        headlessReads.delete(correlationId);
        resolve(null);
      }, REQUEST_TIMEOUT_MS);
      headlessReads.set(correlationId, read);
      sendPacket(encodeListRequest(correlationId, cursor, filters, filters.includeClosed === true), correlationId);
    });
  }

  // readAll walks one filtered listing to its end and answers the rows and the
  // total the server reported, or null when the listing could not be read.
  async function readAll({ owner = null, query = "", includeClosed = false } = {}) {
    const filters = { owner, query, includeClosed };
    const slices = [];
    let cursor = null;
    let total = 0;
    for (let page = 0; page < MAX_READ_PAGES; page++) {
      const result = await readPage(filters, cursor);
      if (result == null || !result.success) return null;
      slices.push(...result.slices);
      total = result.total;
      // A page that carries no row cannot advance the cursor, so the walk ends
      // rather than asking for the same page again.
      if (!result.hasMore || !result.cursor || result.slices.length === 0) return { slices, total };
      cursor = result.cursor;
    }
    return { slices, total };
  }

  // A read is abandoned when the connection it was asked over is gone: the answer
  // would name a listing the next session knows nothing about.
  function cancelHeadlessReads() {
    for (const read of headlessReads.values()) {
      clearTimeout(read.timer);
      read.resolve(null);
    }
    headlessReads.clear();
  }

  // Both the register and headless reads use the decoded correlation: a review
  // count trailer may follow it.
  function handleSliceList(dataView) {
    const page = window.NRCFrames.decodeTaskSliceList(dataView);
    const { correlationId } = page;
    // A headless read owns its correlation id, so a derived view can walk the whole
    // listing while the register asks for its own pages.
    const headless = headlessReads.get(correlationId);
    if (headless) {
      headlessReads.delete(correlationId);
      clearTimeout(headless.timer);
      headless.resolve(page);
      return;
    }
    if (!pendingList || correlationId !== pendingList.correlationId) return;

    if (page.roomId !== state.roomId) return;
    const { success, hasMore, cursor, total, assignedTasks, unassignedTasks, error } = page;

    const request = pendingList;
    const first = request.cursor === null;
    clearTimeout(request.timer);
    pendingList = null;
    state.loadingMore = false;
    request.slices = page.slices;
    if (!success) {
      request.settle?.(false);
      if (first) {
        state.mode = "error";
        state.error = error || "Slice listing failed";
      } else {
        state.pageError = error || "The next page could not be loaded.";
      }
      render();
      return;
    }

    // The question is asked before the rows are replaced, because it reads the
    // record the rows still name.
    const selected = selectedSlice();
    const keepRecord = state.selected !== null && (recordDirty() || explicitSelection);
    state.slices = first ? request.slices : state.slices.concat(request.slices);
    state.total = total;
    state.hasMore = hasMore;
    state.cursor = cursor;
    // The workspace counters are folded on the first page of an unfiltered
    // listing, so a later page has nothing to say about them.
    if (first) {
      state.assignedTasks = assignedTasks;
      state.unassignedTasks = unassignedTasks;
    }
    state.mode = "ready";
    state.error = "";
    state.pageError = "";
    // Background pages retain explicit navigation and drafts even outside the
    // filter. An explicit filter change lets a clean record follow the register.
    const carried = state.selected !== null && state.slices.some((slice) => slice.sliceId === state.selected);
    retainedSlice = !carried && keepRecord ? selected : null;
    if (retainedSlice) recordRefreshRequired = true;
    if (!carried && !keepRecord) {
      state.selected = state.slices.length ? state.slices[0].sliceId : null;
    }
    // Derived views (the attention register) re-read the work streams when they
    // change. The announcement is a courtesy, not a contract: a minimal harness
    // without an event model still exercises the register. It is made only for a
    // listing that differs from the one before, because the register asks for the
    // listing itself and would otherwise answer its own request with another walk —
    // and only for a first page, because a continuation page carries more of the
    // same work streams rather than new ones.
    if (first) {
      const signature = state.slices.map((slice) => [slice.sliceId, slice.name, slice.owner, slice.flags,
        slice.backlog, slice.todo, slice.inProgress, slice.done, slice.blocked, slice.notes,
        slice.files, slice.tickets, slice.reviews ?? 0, slice.lastMovedAt].join(":")).join("|");
      if (signature !== listSignature) {
        listSignature = signature;
        if (typeof document?.dispatchEvent === "function") {
          document.dispatchEvent(new CustomEvent("nrc:slices-changed", { detail: { total } }));
        }
      }
    }
    loadDetail();
    request.settle?.(true);
    // A page that does not fill the register leaves nothing to scroll, so the next
    // one is asked for without waiting for a scroll event.
    afterRender(loadMoreNearEnd);
  }

  // ---------------------------------------------------------------------------
  // Selection
  // ---------------------------------------------------------------------------

  function selectedSlice() {
    if (retainedSlice?.sliceId === state.selected) return retainedSlice;
    return state.slices.find((slice) => slice.sliceId === state.selected) ?? null;
  }

  async function select(sliceId, { focusDetail = false, retryDetail = false, refreshSummary = true } = {}) {
    const id = BigInt(sliceId);
    const generation = ++selectionGeneration;
    let refreshedSummary = false;
    // A failed register refresh can leave a stale row in the current page.
    const current = retainedSlice?.sliceId === id ? retainedSlice : state.slices.find(slice => slice.sliceId === id);
    if (!current || (refreshSummary && staleSummaries.has(current))) {
      const lookup = { id, generation, stale: false, changes: new Set() };
      selectionLookup = lookup;
      try {
        let cursor = null;
        for (let page = 0; page < MAX_READ_PAGES; page++) {
          lookup.stale = false;
          lookup.changes.clear();
          const result = await readPage({ includeClosed: true }, cursor);
          if (generation !== selectionGeneration || lookup.deleted || !result?.success) return false;
          const slice = result.slices.find((row) => row.sliceId === id);
          if (slice) {
            // A mutation can arrive after the page's snapshot but before we
            // install it. Load the record, but don't advertise those totals.
            if (lookup.stale) staleSummaries.add(slice);
            const refs = summaryMembership?.id === id ? summaryMembership.refs : null;
            summaryMembership = { id, refs, changes: lookup.changes };
            const index = state.slices.findIndex(row => row.sliceId === id);
            if (index === -1) {
              retainedSlice = slice;
            } else {
              state.slices[index] = slice;
              retainedSlice = null;
            }
            refreshedSummary = true;
            break;
          }
          if (!result.hasMore || !result.cursor || result.slices.length === 0) break;
          cursor = result.cursor;
        }
        if (!refreshedSummary) return false;
      } finally {
        if (selectionLookup === lookup) selectionLookup = null;
      }
    }
    explicitSelection = true;
    const view = document.getElementById("sliceView");
    // On a phone the record is a drill-in behind the register, so a tap has to
    // reveal it even when the tapped row is the slice already selected: the
    // listing preselects its first row, which is the row most likely tapped.
    if (view && window.matchMedia?.("(max-width: 768px)").matches) {
      view.dataset.sliceMobileDetail = "true";
    }
    if (state.selected !== id) {
      if (retainedSlice?.sliceId !== id) retainedSlice = null;
      state.selected = id;
      state.createOpen = false;
      state.writeError = "";
      state.refreshError = "";
      loadDetail();
    } else if (refreshedSummary || (retryDetail && !detailLoading &&
        (state.detail.mode === "error" || state.refreshError))) {
      loadDetail();
    }
    if (focusDetail) view?.querySelector(".slice-record")?.focus?.({ preventScroll: true });
    return true;
  }

  async function showInspector(ref, stillCurrent) {
    if (!(await select(ref.id)) || !stillCurrent()) return false;
    const record = document.getElementById("sliceRecord");
    const host = document.getElementById("inspectorEntityHost");
    const header = document.getElementById("inspectorHeader");
    if (!record || !host || !header) return false;
    if (state.detailSliceId !== ref.id) {
      updateHtml(record, '<p class="slice-empty">Loading slice…</p>');
    }
    recordHome = record.parentElement;
    inspectorRecord = record;
    host.replaceChildren(record);
    header.innerHTML = `<div class="inspector-identity-row"><span class="header-text identity-reference">SLICE #${ref.id}</span>${window.NRCDetailUI.renderHeaderMetadata([], 2, ref.id)}<span class="inspector-cell-label">STATE</span><span id="sliceInspectorState" class="detail-save-state" role="status" aria-live="polite">LOADING</span></div><div class="inspector-mode-row"><button type="button" id="sliceInspectorSave" class="btn btn--primary header-operation inspector-matrix-control" data-slice-action="save" data-inspector-command="s" title="Save slice (S)" disabled><span>SAVE</span></button>${window.NRCDetailUI.renderCloseControl("sliceInspectorClose")}</div>`;
    record.addEventListener("input", syncInspectorState);
    record.addEventListener("change", syncInspectorState);
    document.getElementById("sliceInspectorClose").onclick = () => window.NRCInspector.close();
    render();
    return true;
  }

  function refreshInspector(ref) {
    if (!inspectorRecord || state.selected !== ref.id) return false;
    const refresh = select(ref.id, { retryDetail: true });
    const generation = selectionGeneration;
    void refresh.then(found => {
      if (found || generation !== selectionGeneration) return;
      state.refreshError = "Slice totals could not be refreshed. Reopen the link to retry.";
      render();
    });
    return true;
  }

  function clearInspector() {
    ++selectionGeneration;
    if (!inspectorRecord) return;
    inspectorRecord.removeEventListener("input", syncInspectorState);
    inspectorRecord.removeEventListener("change", syncInspectorState);
    recordHome.append(inspectorRecord);
    inspectorRecord.nrcMarkup = null;
    paintedFields = null;
    inspectorRecord = null;
    recordHome = null;
    render();
  }

  function syncInspectorState() {
    if (!inspectorRecord) return;
    const ready = state.detail.mode === "ready" && state.detailSliceId === state.selected;
    const label = state.writePending ? "SAVING" : state.writeError || state.detail.mode === "error" ? "ERROR" :
      !ready || recordRefreshRequired ? "LOADING" : recordDirty() ? "UNSAVED" : "SAVED";
    const status = document.getElementById("sliceInspectorState");
    if (status) {
      status.textContent = label;
      status.dataset.saveState = label;
    }
    const save = document.getElementById("sliceInspectorSave");
    if (save) save.disabled = state.writePending || recordRefreshRequired || !ready;
  }

  // The owner and the outcome are live fields on the record, so a selection
  // change that would replace them asks first. The task and note lists guard
  // their clicks and their arrow keys the same way.
  function recordDirty() {
    const slice = selectedSlice();
    // Only the record on screen can carry edits; a record that has not arrived
    // yet, or one that belongs to another slice, has no fields to lose.
    if (!slice || state.detail.mode !== "ready" || state.detailSliceId !== slice.sliceId) return false;
    const fields = recordFields(slice);
    const owner = document.getElementById("sliceOwner")?.value ?? fields.owner;
    const outcome = document.getElementById("sliceOutcome")?.value ?? fields.outcome;
    const group = document.getElementById("sliceGroup")?.value || fields.group;
    return owner !== fields.owner || outcome !== fields.outcome || group !== fields.group;
  }

  async function confirmDiscardRecordEdits() {
    if (!recordDirty()) return true;
    return Boolean(await window.NRCDialog.confirm("Discard unsaved changes to this slice?", {
      title: "UNSAVED CHANGES",
      confirmLabel: "Discard",
    }));
  }

  // selectGuarded is the interactive selection: a click or an arrow key must not
  // take the record — and whatever was typed into it — away without an answer.
  // The generation marks the newest request, so a second keypress while the
  // question is open cannot apply a second time.
  async function selectGuarded(sliceId) {
    const id = BigInt(sliceId);
    // Opening a listed row must not wait on an optional summary read.
    if (id === state.selected) return select(id, { refreshSummary: false });
    const generation = ++selectionGeneration;
    if (!(await confirmDiscardRecordEdits())) return false;
    if (generation !== selectionGeneration) return false;
    return select(id, { refreshSummary: false });
  }

  // ---------------------------------------------------------------------------
  // Membership
  // ---------------------------------------------------------------------------

  // memberRefs reads the slice's membership out of the edge cache. The caller
  // loads every page first; everything after that is local, so rendering a member
  // list costs no request.
  function memberRefs(sliceId) {
    const targetType = edgeTargets().Asset;
    const relation = edgeRelations().MemberOf;
    return window.NRCEdges.getEdgesForEntity(0n, targetType, sliceId)
      .filter((edge) => edge.relation === relation)
      .map((edge) => {
        const sliceIsTarget = edge.targetType === targetType && edge.targetId === sliceId;
        return {
          type: sliceIsTarget ? edge.sourceType : edge.targetType,
          id: sliceIsTarget ? edge.sourceId : edge.targetId,
          edgeId: edge.edgeId,
        };
      });
  }

  // sliceRecordData reads the slice's own record from the asset cache. The wire
  // listing carries the counters; the owner, the outcome and the closure live in
  // the record, so the record is requested alongside the members.
  function sliceRecordData(slice) {
    const asset = window.NRCAssets?.roomAssets?.get(0n)?.get(slice.sliceId);
    if (!asset?.preview) return null;
    try {
      const parsed = JSON.parse(asset.preview);
      if (typeof parsed?.closed_at === "number" && !Number.isSafeInteger(parsed.closed_at)) {
        // JSON.parse rounds large integers. Recover only the top-level field
        // from the original JSON, skipping nested objects and quoted text.
        let depth = 0;
        for (const { 0: token, index } of asset.preview.matchAll(/"(?:\\.|[^"\\])*"|[{}\[\]]/gs)) {
          if (token === "{" || token === "[") depth++;
          else if (token === "}" || token === "]") depth--;
          else if (depth === 1 && JSON.parse(token) === "closed_at") {
            const integer = /^\s*:\s*(-?\d+)\s*(?=[,}])/.exec(asset.preview.slice(index + token.length));
            if (integer) parsed.closed_at = BigInt(integer[1]);
          }
        }
      }
      return parsed && typeof parsed === "object" ? parsed : null;
    } catch {
      return null;
    }
  }

  // The record's two live fields, as the record holds them. The owner falls back
  // to the listing's copy, which is what the field shows until the record lands:
  // the register and the record are read together, so a render must not wait for
  // one of them to name the owner.
  function recordFields(slice) {
    const record = sliceRecordData(slice) ?? {};
    const group = String((record.version === 2 ? record.group_id : undefined) ?? slice.groupId ?? 0);
    return {
      sliceId: slice.sliceId,
      owner: record.owner ?? slice.owner ?? "",
      outcome: record.outcome ?? "",
      group: groups.has(group) ? group : "0",
    };
  }

  function loadDetail() {
    const generation = ++detailGeneration;
    const slice = selectedSlice();
    if (!slice) {
      detailLoading = false;
      summaryMembership = null;
      recordRefreshRequired = false;
      state.detailSliceId = null;
      state.detail = { mode: "idle", error: "" };
      state.members = { mode: "idle", tasks: [] };
      state.notes = { mode: "idle", assets: [] };
      state.files = { mode: "idle", assets: [] };
      state.tickets = { mode: "idle", assets: [] };
      state.reviews = { mode: "idle", assets: [] };
      state.refreshError = "";
      render();
      return;
    }
    // A refresh must not blank what is already on screen. The record only says
    // "loading" when it has nothing for this slice yet, because replacing the
    // member rows takes the row out from under a click that is on its way to it:
    // the press lands on the old node, the release on the new one, and the click
    // is dispatched at the container, where it means nothing.
    const showing = state.detailSliceId === slice.sliceId && state.members.mode === "ready";
    if (summaryMembership?.id !== slice.sliceId) {
      summaryMembership = { id: slice.sliceId, refs: null, changes: new Set() };
    }
    const cachedName = sliceRecordData(slice)?.name;
    recordRefreshRequired = recordRefreshRequired || Boolean(cachedName && cachedName !== slice.name);
    detailLoading = true;
    if (!showing) {
      state.detailSliceId = null;
      state.detail = { mode: "loading", error: "" };
      state.members = { mode: "loading", tasks: [] };
      state.notes = { mode: "loading", assets: [] };
      state.files = { mode: "loading", assets: [] };
      state.tickets = { mode: "loading", assets: [] };
      state.reviews = { mode: "loading", assets: [] };
      state.refreshError = "";
    }
    render();

    // The record and the members are read together: the record carries the
    // owner, the outcome and the closure, and the edges carry the members.
    const record = new Promise((resolve, reject) => {
      window.NRCAssets.requestAsset(0n, slice.sliceId, {
        force: recordRefreshRequired,
        storedPreview: true,
        onSuccess: (detail) => {
          if (generation === detailGeneration) {
            recordRefreshRequired = false;
            const current = sliceRecordData(slice);
            if (current) {
              slice.name = current.name;
              slice.owner = current.owner ?? "";
              slice.flags = current.closed ? slice.flags | FLAG_CLOSED : slice.flags & ~FLAG_CLOSED;
            }
          }
          resolve(detail);
        },
        onError: detail => reject(new Error(detail?.message || "Slice record could not be loaded.")),
      });
    });

    const members = resolveMembers(slice, () => generation !== detailGeneration);

    Promise.all([record, members])
      .then(([, resolved]) => {
        if (generation !== detailGeneration) return;
        state.detailSliceId = slice.sliceId;
        state.members = { mode: "ready", tasks: resolved.tasks, ...resolved.page };
        state.notes = { mode: "ready", assets: resolved.notes };
        state.files = { mode: "ready", assets: resolved.files };
        state.tickets = { mode: "ready", assets: resolved.tickets };
        state.reviews = { mode: "ready", assets: resolved.reviews };
        state.detail = { mode: "ready", error: "" };
        state.refreshError = "";
        detailLoading = false;
        render();
      })
      .catch((failure) => {
        if (generation !== detailGeneration) return;
        detailLoading = false;
        // A refresh that fails leaves the last known list in place and says so;
        // erasing a list the reader can still use would be the worse answer.
        if (showing) {
          state.refreshError = "Slice could not be refreshed; this is the last known list.";
          render();
          return;
        }
        state.detailSliceId = null;
        state.detail = { mode: "error", error: failure.message || "Slice could not be loaded." };
        state.members = { mode: "error", tasks: [] };
        state.notes = { mode: "error", assets: [] };
        state.files = { mode: "error", assets: [] };
        state.tickets = { mode: "error", assets: [] };
        state.reviews = { mode: "error", assets: [] };
        render();
      });
  }

  async function resolveMembers(slice, isCancelled) {
    let page;
    do {
      page = await window.NRCEdges.requestEdgePage(0n, edgeTargets().Asset, slice.sliceId, {
        limit: MEMBER_PAGE_LIMIT, session: page?.session, isCancelled,
      });
      if (isCancelled()) return;
    } while (page?.hasMore);

    const refs = memberRefs(slice.sliceId);
    // A direct-link summary can arrive before we know which task events apply.
    // Reconcile those events before hydrating and painting the member rows.
    if (summaryMembership?.id === slice.sliceId) {
      const { changes } = summaryMembership;
      if (refs.some(ref => changes.has(`${ref.type}:${ref.id}`))) staleSummaries.add(slice);
      summaryMembership.refs = refs;
      changes.clear();
    }
    const workOrder = taskSort === "workOrder";
    const [result, assets] = await Promise.all([
      workOrder ? window.NRCTaskQuery.requestPage({ sort: "workOrder", sliceId: slice.sliceId })
        : window.NRCTasks.requestTasksByIds(0n, refs.filter(ref => ref.type === edgeTargets().Task).map(ref => ref.id)),
      window.NRCAssets.requestAssetsByIds(0n, refs.filter(ref => ref.type !== edgeTargets().Task).map(ref => ref.id)),
    ]);
    const tasks = workOrder ? result.tasks : result;
    if (!workOrder) tasks.sort((a, b) => Number((a.createdAt ?? 0n) - (b.createdAt ?? 0n)));
    return {
      tasks,
      page: workOrder ? { hasMore: result.hasMore, cursor: result.cursor, total: result.total } : {},
      notes: assets.filter(asset => asset.assetType === NOTE_ASSET_TYPE),
      files: assets.filter(asset => asset.assetType === FILE_ASSET_TYPE),
      tickets: assets.filter(asset => asset.assetType === TICKET_ASSET_TYPE),
      reviews: assets.filter(asset => asset.assetType === REVIEW_FORM_ASSET_TYPE),
    };
  }

  function setTaskSort(value) {
    const next = value === "workOrder" ? "workOrder" : "createdAt";
    if (taskSort === next) return;
    taskSort = next;
    state.members = { mode: "loading", tasks: [] };
    loadDetail();
  }

  async function loadMoreTasks() {
    const slice = selectedSlice();
    const members = state.members;
    if (!slice || taskSort !== "workOrder" || !members.hasMore || members.loadingMore || detailLoading) return;
    const generation = detailGeneration;
    members.loadingMore = true;
    members.error = "";
    render();
    try {
      const page = await window.NRCTaskQuery.requestPage({ sort: "workOrder", sliceId: slice.sliceId }, members.cursor);
      if (generation !== detailGeneration) return;
      const ids = new Set(members.tasks.map(task => task.id));
      members.tasks.push(...page.tasks.filter(task => !ids.has(task.id)));
      Object.assign(members, { hasMore: page.hasMore, cursor: page.cursor, total: page.total });
    } catch (error) {
      if (generation === detailGeneration) members.error = error.message || "Task page could not be loaded.";
    } finally {
      if (generation === detailGeneration) { members.loadingMore = false; render(); }
    }
  }

  // assignMembers links entities to the slice. The picker and the edge RPC are
  // the shared ones, so a slice member is an ordinary member-of edge.
  function assignMembers(kind, entityIds) {
    const slice = selectedSlice();
    if (!slice || !entityIds.length) return;
    if (!connected()) {
      state.writeError = "OFFLINE — reconnect before assigning a member.";
      render();
      return;
    }
    const targetType = kind === "task" ? edgeTargets().Task : edgeTargets().Asset;
    state.writePending = true;
    state.writeError = "";
    render();
    let pending = entityIds.length;
    const settle = (message) => {
      state.writePending = false;
      state.writeError = message ?? "";
      invalidate({ debounce: false });
      loadDetail();
      render();
    };
    for (const entityId of entityIds) {
      const sent = window.NRCEdges.sendCreateEdge(
        0n, targetType, entityId, edgeTargets().Asset, slice.sliceId, edgeRelations().MemberOf,
        {
          onSuccess: () => { if (--pending <= 0) settle(""); },
          onError: (detail) => { if (--pending <= 0) settle(detail?.message || "Assign failed"); },
        },
      );
      if (sent == null) {
        pending = 0;
        settle("Assign was not sent.");
        return;
      }
    }
  }

  function unassignMember(kind, entityId) {
    const slice = selectedSlice();
    if (!slice) return;
    const targetType = kind === "task" ? edgeTargets().Task : edgeTargets().Asset;
    const ref = memberRefs(slice.sliceId).find((entry) => entry.type === targetType && entry.id === entityId);
    if (!ref) {
      state.writeError = "No membership to remove.";
      render();
      return;
    }
    if (!connected()) {
      state.writeError = "OFFLINE — reconnect before removing a member.";
      render();
      return;
    }
    state.writePending = true;
    state.writeError = "";
    render();
    const sent = window.NRCEdges.sendDeleteEdge(0n, ref.edgeId, {
      onSuccess: () => {
        state.writePending = false;
        invalidate({ debounce: false });
        loadDetail();
        render();
      },
      onError: (detail) => {
        state.writePending = false;
        state.writeError = detail?.message || "Unassign failed";
        render();
      },
    });
    if (sent == null) {
      state.writePending = false;
      state.writeError = "Unassign was not sent.";
      render();
    }
  }

  // ---------------------------------------------------------------------------
  // Writes
  // ---------------------------------------------------------------------------

  function slicePreview(name, { owner = "", outcome = "", closed = false, closedAt = 0, closedBy = "", groupId } = {}) {
    const preview = JSON.stringify({
      version: groupId === undefined ? 1 : 2,
      name,
      owner,
      outcome,
      closed,
      closed_by: closedBy,
      group_id: groupId,
    });
    // BigInt interpolation supplies digits, never quoted or user-provided JSON.
    const timestamp = typeof closedAt === "bigint" ? String(closedAt) : JSON.stringify(Number(closedAt));
    return `${preview.slice(0, -1)},"closed_at":${timestamp}}`;
  }

  // createSlice materializes a work stream. Everything after this is assignment:
  // the record carries the owner, the outcome and the closure, and the members
  // are edges.
  function createSlice(name, { owner = "", outcome = "" } = {}) {
    const trimmed = String(name ?? "").trim();
    if (!trimmed) {
      state.writeError = "A slice needs a name.";
      render();
      return;
    }
    if (encoder.encode(trimmed).length > MAX_PROJECT_LENGTH) {
      state.writeError = `A slice name is limited to ${MAX_PROJECT_LENGTH} bytes.`;
      render();
      return;
    }
    if (!connected()) {
      state.writeError = "OFFLINE — reconnect before creating a slice.";
      render();
      return;
    }
    const preview = slicePreview(trimmed, { owner, outcome });
    if (encoder.encode(preview).length > window.NRCAssets.MAX_PREVIEW_LENGTH) {
      state.writeError = "Slice record exceeds the preview limit; shorten the outcome.";
      render();
      return;
    }
    state.writePending = true;
    state.writeError = "";
    render();
    const sent = window.NRCAssets.sendCreateAsset(0n, SLICE_ASSET_TYPE, 0, 0n, preview, outcome, 0, {
      onSuccess: (detail) => {
        state.writePending = false;
        state.createOpen = false;
        // A slice is created without an owner, so a filter that would hide it is
        // dropped: the register has to show the slice that was just made.
        state.filters = { owner: null, query: "", project: "", group: "" };
        invalidate({ debounce: false });
        select(detail.asset.assetId);
        render();
      },
      onError: (detail) => {
        state.writePending = false;
        state.writeError = detail?.message || "Slice could not be created";
        render();
      },
    });
    if (sent == null) {
      state.writePending = false;
      state.writeError = "Create was not sent.";
      render();
    }
  }

  // saveRecord writes the owner and the outcome from the open fields. Every slice
  // has a record, so this is always an update.
  function saveRecord() {
    const slice = selectedSlice();
    if (!slice || recordRefreshRequired) return;
    if (!connected()) {
      state.writeError = "OFFLINE — reconnect before changing a slice.";
      render();
      return;
    }
    const record = sliceRecordData(slice) ?? {};
    const owner = document.getElementById("sliceOwner")?.value ?? record.owner ?? "";
    const outcome = document.getElementById("sliceOutcome")?.value ?? record.outcome ?? "";
    const currentGroup = recordFields(slice).group;
    const group = document.getElementById("sliceGroup")?.value || currentGroup;
    const next = {
      owner,
      outcome,
      closed: isClosed(slice),
      closedAt: record.closed_at ?? 0,
      closedBy: record.closed_by ?? "",
      groupId: group === currentGroup ? undefined : group,
    };
    if (owner.length > MAX_OWNER_LENGTH || outcome.length > MAX_OUTCOME_LENGTH) {
      state.writeError = "Owner or outcome exceeds the record limit.";
      render();
      return;
    }
    const preview = slicePreview(record.name ?? slice.name, next);
    if (encoder.encode(preview).length > window.NRCAssets.MAX_PREVIEW_LENGTH) {
      state.writeError = "Slice record exceeds the preview limit; shorten the outcome.";
      render();
      return;
    }
    state.writePending = true;
    state.writeError = "";
    render();
    const sent = window.NRCAssets.sendUpdateAsset(0n, slice.sliceId, preview, outcome, SLICE_ASSET_TYPE, 0, {
      onSuccess: () => {
        state.writePending = false;
        invalidate({ debounce: false });
        loadDetail();
        render();
      },
      onError: (detail) => {
        state.writePending = false;
        state.writeError = detail?.message || "Slice update failed";
        render();
      },
    });
    if (sent == null) {
      state.writePending = false;
      state.writeError = "Update was not sent.";
      render();
    }
  }

  function setClosed(slice, closed) {
    if (recordRefreshRequired) return;
    const record = sliceRecordData(slice) ?? {};
    const owner = record.owner ?? slice.owner ?? "";
    const outcome = document.getElementById("sliceOutcome")?.value ?? record.outcome ?? "";
    const next = {
      owner,
      outcome,
      closed,
      closedAt: closed ? BigInt(Date.now()) * 1000000n : 0,
      closedBy: closed ? identity() : "",
    };
    const preview = slicePreview(record.name ?? slice.name, next);
    if (encoder.encode(preview).length > window.NRCAssets.MAX_PREVIEW_LENGTH) {
      state.writeError = "Slice record exceeds the preview limit; shorten the outcome.";
      render();
      return;
    }
    state.writePending = true;
    state.writeError = "";
    render();
    window.NRCAssets.sendUpdateAsset(0n, slice.sliceId, preview, next.outcome, SLICE_ASSET_TYPE, 0, {
      onSuccess: () => {
        state.writePending = false;
        invalidate({ debounce: false });
        loadDetail();
        render();
      },
      onError: (detail) => {
        state.writePending = false;
        state.writeError = detail?.message || "Slice update failed";
        render();
      },
    });
  }

  function closeSlice(slice) {
    setClosed(slice, true);
  }

  function reopenSlice(slice) {
    setClosed(slice, false);
  }

  // deleteSlice removes the slice and its memberships. Deleting is the one act
  // that cannot be undone: closure has REOPEN, membership has assign. So the
  // dialog names what is released before anything is sent, and the members are
  // never part of it — they are records of their own and stay.
  async function deleteSlice(slice) {
    if (!slice) return false;
    if (!connected()) {
      state.writeError = "OFFLINE — reconnect before deleting a slice.";
      render();
      return false;
    }
    const members = memberCount(slice);
    const message = members
      ? `Delete slice “${slice.name}”? Its ${members} ${members === 1 ? "membership is" : "memberships are"} released and the record, including its outcome, is gone. The member records themselves stay.`
      : `Delete slice “${slice.name}”? The record is gone, and nothing was assigned to it.`;
    const confirmed = await window.NRCDialog.confirm(message, { title: "DELETE SLICE", confirmLabel: "Delete slice" });
    if (!confirmed) return false;
    // The dialog is a round trip, so the connection is checked again after it.
    if (!connected()) {
      state.writeError = "OFFLINE — reconnect before deleting a slice.";
      render();
      return false;
    }
    state.writePending = true;
    state.writeError = "";
    render();
    const sent = window.NRCAssets.sendDeleteAsset(0n, slice.sliceId, {
      onSuccess: () => {
        state.writePending = false;
        if (state.selected === slice.sliceId) state.selected = null;
        // The record that was open is the one that was deleted, so a phone
        // returns to the register instead of the next slice's record.
        const view = document.getElementById("sliceView");
        if (view) view.dataset.sliceMobileDetail = "false";
        invalidate({ debounce: false });
        render();
      },
      onError: (detail) => {
        state.writePending = false;
        state.writeError = detail?.message || "Slice could not be deleted";
        render();
      },
    });
    if (sent == null) {
      state.writePending = false;
      state.writeError = "Delete was not sent.";
      render();
    }
    return true;
  }

  // onAssetDeleted reacts to a slice that is gone, whichever client removed it.
  // The register refreshes and the record closes, so a deleted slice cannot stay
  // on screen as a record that no longer exists.
  function onAssetDeleted(convId, assetId) {
    if (convId !== state.roomId) return;
    if (selectionLookup?.id === assetId) selectionLookup.deleted = true;
    const affectedMember = invalidateMemberSummary(edgeTargets().Asset, assetId, { deleted: true });
    if (groups.delete(String(assetId))) {
      for (const slice of state.slices) if (slice.groupId === assetId) slice.groupId = 0n;
      collapsedGroups.delete(String(assetId));
      if (state.filters.group === String(assetId)) state.filters.group = "";
      if (groupMenu === String(assetId)) groupMenu = "";
    }
    window.NRCInspector?.entityDeleted?.({ roomId: convId, type: "slice", id: assetId });
    if (selectedSlice()?.sliceId === assetId) {
      retainedSlice = null;
      state.selected = null;
      state.detailSliceId = null;
      state.detail = { mode: "idle", error: "" };
      state.members = { mode: "idle", tasks: [] };
      state.notes = { mode: "idle", assets: [] };
      state.files = { mode: "idle", assets: [] };
      state.tickets = { mode: "idle", assets: [] };
      state.reviews = { mode: "idle", assets: [] };
      state.refreshError = "";
    }
    state.tickets.assets = state.tickets.assets.filter(ticket => ticket.assetId !== assetId);
    state.reviews.assets = state.reviews.assets.filter(review => review.assetId !== assetId);
    invalidate({ debounce: false });
    if (affectedMember && selectedSlice()) loadDetail();
    else render();
  }

  // Slice records arrive through the shared asset stream. A mutation changes the
  // register's owner/closure fields and can also change the selected record's
  // outcome, so both surfaces have to follow it without waiting for a reload.
  // Cache fills are reads initiated by this module and must not invalidate the
  // listing again, or loading a record would create a refresh loop. Slice record
  // acknowledgements already refresh through their write callbacks; member note
  // and ticket mutations also affect other slices and their project choices.
  function onAssetChanged(asset, reason, correlationId) {
    if (reason !== "mutation" || asset?.convId !== state.roomId) return;
    if (asset.assetType === SLICE_GROUP_ASSET_TYPE) {
      groups.set(String(asset.assetId), asset.preview);
      render();
      return;
    }
    if (asset.assetType === REVIEW_FORM_ASSET_TYPE) {
      invalidate();
      const index = state.reviews.assets.findIndex(review => review.assetId === asset.assetId);
      if (index !== -1) {
        state.reviews.assets[index] = asset;
        render();
      }
      return;
    }
    if (asset.assetType === TICKET_ASSET_TYPE) {
      invalidate();
      const index = state.tickets.assets.findIndex(ticket => ticket.assetId === asset.assetId);
      if (index !== -1) {
        state.tickets.assets[index] = asset;
        render();
      }
      return;
    }
    if (asset.assetType === NOTE_ASSET_TYPE) {
      // A note can move a slice into or out of the project filter, including a
      // slice outside the loaded rows. Refresh the listing and project facets
      // for local acknowledgements too; ordinary cache reads returned above.
      invalidate();
      const index = state.notes.assets.findIndex(note => note.assetId === asset.assetId);
      if (index !== -1) {
        state.notes.assets[index] = asset;
        render();
      }
      return;
    }
    if (correlationId !== 0) return;
    if (asset.assetType !== SLICE_ASSET_TYPE) return;
    const slice = state.slices.find((slice) => slice.sliceId === asset.assetId) ??
      (retainedSlice?.sliceId === asset.assetId ? retainedSlice : null);
    if (slice) {
      const current = sliceRecordData(slice);
      if (current) {
        slice.name = current.name;
        slice.owner = current.owner ?? "";
        slice.flags = current.closed ? slice.flags | FLAG_CLOSED : slice.flags & ~FLAG_CLOSED;
      }
    }
    invalidate();
    if (selectedSlice()?.sliceId === asset.assetId) render();
  }

  // A move is confirmed by the server before it is drawn anywhere. A member table
  // holds its own snapshot of a task, and a move into a status window the task
  // register does not hold leaves that snapshot as the only copy of the confirmed
  // status, so the confirmation is what the member rows read. Nothing is written
  // here: the register already wrote the move, and this follows its answer.
  function onTaskMoved(taskId, status, orderIndex) {
    let changed = false;
    for (const task of state.members.tasks) {
      if (task.id !== taskId) continue;
      task.status = status;
      task.orderIndex = orderIndex;
      changed = true;
    }
    const affected = invalidateMemberSummary(edgeTargets().Task, taskId);
    if (changed || affected) render();
  }

  // Membership is represented by MemberOf edges. Edge broadcasts are stored
  // before listeners run, so refreshing the selected record can immediately read
  // the new membership. A deleted edge may be absent from the local cache; in
  // that case its relation is unknown and the safe answer is to refresh because
  // the wire deletion carries only the edge id.
  function onEdgeChanged(edge, reason, correlationId) {
    if (edge?.convId !== state.roomId || (reason !== "created" && reason !== "deleted")) return;
    const relationUnknown = reason === "deleted" && edge.relation == null;
    if (!relationUnknown && edge.relation !== edgeRelations().MemberOf) return;

    const affected = invalidateSummary(id => (relationUnknown &&
      (summaryMembership?.id !== id || !summaryMembership.refs ||
        summaryMembership.refs.some(ref => ref.edgeId === edge.edgeId))) ||
      (edge.sourceType === edgeTargets().Asset && edge.sourceId === id) ||
      (edge.targetType === edgeTargets().Asset && edge.targetId === id));
    invalidate();
    if (affected) {
      if (summaryMembership) summaryMembership.refs = null;
      loadDetail();
    }
  }

  // openMemberPicker assigns an existing entity. The picker and the edge RPC are
  // the shared ones.
  function openMemberPicker(anchor, kind) {
    const slice = selectedSlice();
    if (!slice) return;
    if (!window.NRCLinksUI?.openEntityPicker) {
      state.writeError = "Member assignment is unavailable in this client.";
      render();
      return;
    }
    window.NRCLinksUI.openEntityPicker({
      anchor,
      sourceType: edgeTargets().Asset,
      sourceEntity: { convId: 0n, assetId: slice.sliceId },
      kinds: [kind],
      relation: { value: edgeRelations().MemberOf, label: "member-of" },
      className: "slice-member-picker",
      excludedIds: kind === "review" ? new Set(state.reviews.assets.map(asset => asset.assetId)) : null,
      onSelect: (item, relation, isCancelled) => new Promise((resolve, reject) => {
        if (isCancelled()) return resolve();
        const sent = window.NRCEdges.sendCreateEdge(
          0n,
          kind === "task" ? edgeTargets().Task : edgeTargets().Asset, item.id,
          edgeTargets().Asset, slice.sliceId, edgeRelations().MemberOf,
          {
            onSuccess: () => {
              if (!isCancelled()) { invalidate({ debounce: false }); loadDetail(); }
              resolve();
            },
            onError: (detail) => reject(new Error(detail?.message || "Assign failed")),
          },
        );
        if (sent == null) reject(new Error("Request was not sent"));
      }),
    });
  }

  // ---------------------------------------------------------------------------
  // Rendering
  // ---------------------------------------------------------------------------

  // A field the reader has typed into is the reader's text; a field that still
  // holds what was painted is the record's own value and follows the record. So
  // an update from elsewhere stays visible, and a background refresh — which
  // re-renders the record — cannot take text that was never saved. `painted` is
  // what the fields were last painted with, not what they are about to be.
  function liveDraft(painted) {
    const slice = selectedSlice();
    if (!painted || !slice || painted.sliceId !== slice.sliceId) return null;
    const owner = document.getElementById("sliceOwner");
    const outcome = document.getElementById("sliceOutcome");
    const group = document.getElementById("sliceGroup");
    if (!owner && !outcome) return null;
    const draft = {
      owner: owner && owner.value !== painted.owner ? owner.value : null,
      outcome: outcome && outcome.value !== painted.outcome ? outcome.value : null,
      group: group?.value && group.value !== painted.group ? group.value : null,
    };
    if (draft.owner === null && draft.outcome === null && draft.group === null) return null;
    // Where the caret sits is part of what the reader is doing, so the text goes
    // back where it was typed instead of to the end of the field.
    const focused = document.activeElement;
    if (focused === owner || focused === outcome) {
      draft.caret = { id: focused.id, start: focused.selectionStart, end: focused.selectionEnd };
    }
    return draft;
  }

  // The value goes back only when it differs, so a render that left the field
  // alone does not move the caret.
  function putFieldValue(field, value, caret) {
    if (field.value !== value) field.value = value;
    if (caret?.id === field.id && document.activeElement === field) {
      field.setSelectionRange(caret.start, caret.end);
    }
  }

  function applyDraft(draft) {
    if (!draft) return;
    const owner = document.getElementById("sliceOwner");
    if (owner && draft.owner !== null) putFieldValue(owner, draft.owner, draft.caret);
    const outcome = document.getElementById("sliceOutcome");
    if (outcome && draft.outcome !== null) putFieldValue(outcome, draft.outcome, draft.caret);
    const group = document.getElementById("sliceGroup");
    if (group && (draft.group === "0" || groups.has(draft.group))) group.value = draft.group;
  }

  function render() {
    const view = document.getElementById("sliceView");
    if (!view) return;
    const list = document.getElementById("sliceRegisterList");
    const record = document.getElementById("sliceRecord");
    const status = document.getElementById("sliceStatus");
    const count = document.getElementById("sliceResultsCount");
    const createRow = document.getElementById("sliceCreateRow");
    const createButton = document.getElementById("sliceCreateBtn");

    const loaded = state.slices.length;
    const loading = connected() && (state.mode === "loading" || state.loadingMore);
    const showLoading = loadingIndicator.update(loading);
    list?.setAttribute("aria-busy", String(loading));
    if (count) {
      const open = state.slices.reduce((sum, slice) => sum + openCount(slice), 0);
      // Name searches omit the total; the open count always describes drawn rows.
      const scope = queryText() ? `${loaded} SLICES` : state.hasMore ? `${loaded} / ${state.total} SLICES` : `${state.total} SLICES`;
      const unassigned = state.unassignedTasks ? ` · ${state.unassignedTasks} TASKS WITHOUT A SLICE` : "";
      if (state.mode !== "loading" || loaded || showLoading) {
        count.textContent = state.mode === "loading" && !loaded ? "LOADING SLICES…" : `${scope} / ${open} OPEN${unassigned}`;
      }
    }

    if (status) {
      const message = state.mode === "error" ? state.error :
        state.pageError ? state.pageError :
        ownerError ? ownerError : projectError ? projectError :
        state.mode === "loading" && !loaded ? (showLoading ? "LOADING SLICES…" : "") :
        state.loadingMore ? (showLoading ? "LOADING MORE SLICES…" : "") :
        state.mode === "ready" && !loaded && filterActive() ? "NO SLICES MATCH THE FILTER" :
        state.mode === "ready" && !loaded ? "NO SLICES IN THIS WORKSPACE" : "";
      status.textContent = message;
      status.dataset.state = state.mode === "error" || state.pageError || ownerError || projectError ? "error" : "info";
      status.hidden = message === "";
    }

    if (createRow) createRow.hidden = !state.createOpen;
    if (createButton) createButton.setAttribute("aria-expanded", String(state.createOpen));

    const slice = selectedSlice();
    const fields = slice ? recordFields(slice) : null;
    const draft = liveDraft(paintedFields);
    updateHtml(list, renderGroups());
    const groupStatus = document.getElementById("sliceGroupError");
    if (groupStatus) { groupStatus.hidden = !groupError; groupStatus.textContent = groupError; }
    const detailReady = !slice ||
      (state.detail.mode === "ready" && state.detailSliceId === slice.sliceId);
    if (record) {
      record.inert = !detailReady;
      record.setAttribute("aria-busy", String(Boolean(slice) && detailLoading));
    }
    if (record && !detailReady) {
      if (state.detail.mode === "error") {
        updateHtml(record, `<p class="slice-empty">${escape(state.detail.error)}</p>`);
        record.inert = false;
      }
      syncFilterControls();
      syncInspectorState();
      return;
    }
    updateHtml(record, renderRecord(fields), { preserveSections: paintedFields?.sliceId === slice?.sliceId });
    // The fields are painted with the record's own values; what the reader typed
    // over them is put back, and remembered for the next render to read again.
    paintedFields = fields;
    applyDraft(draft);
    syncInspectorState();

    window.NRCDetailUI?.bindSuggestedInput(document.getElementById("sliceOwner"), {
      name: "OWNER",
      person: true,
      suggestions: () => window.NRCTasks?.getFieldChoices?.("assignee", 0n) || [],
    });

    // The filter controls are painted from the state on every render, so a
    // listing that arrived with new owners offers them without a second path.
    syncFilterControls();
  }

  function renderGroups() {
    const buckets = new Map();
    for (const slice of state.slices) {
      const id = String(slice.groupId ?? 0);
      const key = groups.has(id) ? id : "0";
      if (!buckets.has(key)) buckets.set(key, []);
      buckets.get(key).push(slice);
    }
    const ungrouped = buckets.get("0") ?? [];
    const reveal = !!queryText() || !!state.filters.group;
    const sections = sortedGroups().map(([id, name]) => {
      const rows = buckets.get(id) ?? [];
      if (!rows.length || (state.filters.group && state.filters.group !== id)) return "";
      const expanded = reveal || !collapsedGroups.has(id);
      return `<section class="slice-group">
        <div class="slice-group-head">
          <button id="sliceGroupToggle-${id}" class="btn btn--ghost" type="button" data-slice-action="toggle-group" data-group-id="${id}" aria-expanded="${expanded}" aria-controls="sliceGroupRows-${id}">${expanded ? "▾" : "▸"} ${escape(name)}</button>
          <button id="sliceGroupMenu-${id}" class="btn btn--ghost" type="button" data-slice-action="group-menu" data-group-id="${id}" aria-expanded="${groupMenu === id}" aria-label="Actions for ${escape(name)}">⋯</button>
        </div>
        ${groupMenu === id ? `<div class="slice-group-actions"><button class="btn" type="button" data-slice-action="rename-group" data-group-id="${id}">RENAME</button><button class="btn btn--danger" type="button" data-slice-action="dissolve-group" data-group-id="${id}">DISSOLVE</button></div>` : ""}
        <div class="slice-group-rows" id="sliceGroupRows-${id}" ${expanded ? "" : "hidden"}>${expanded ? rows.map(renderRow).join("") : ""}</div>
      </section>`;
    });
    if (ungrouped.length && (!state.filters.group || state.filters.group === "0")) sections.push(`<section class="slice-group" aria-label="Ungrouped slices"><div class="slice-group-head slice-group-label">UNGROUPED</div><div class="slice-group-rows">${ungrouped.map(renderRow).join("")}</div></section>`);
    return sections.join("");
  }

  function renderRow(slice) {
    const selected = slice.sliceId === state.selected;
    const classes = ["slice-row"];
    if (isClosed(slice)) classes.push("slice-row--closed");
    const idleHours = ageHours(slice.lastMovedAt);
    if (idleHours !== null && idleHours >= REGISTER_STALE_HOURS) classes.push("slice-row--cold");
    return `<button type="button" class="${classes.join(" ")}" data-slice-id="${slice.sliceId}" aria-pressed="${selected}">
      <span class="slice-row-copy">
        <span class="slice-row-head">
          <strong class="slice-row-title">${escape(slice.name)}</strong>
          <span class="slice-row-count">${memberCount(slice)} MEM</span>
        </span>
        ${renderShape(slice)}
        <span class="slice-row-meta">${metaLine(slice)}</span>
      </span>
    </button>`;
  }

  function renderRecord(fields) {
    const slice = selectedSlice();
    if (!slice || !fields) {
      return `<p class="slice-empty">Select a slice to see its members, outcome and closure.</p>`;
    }
    const members = state.members;
    const notes = state.notes;
    const files = state.files;
    // Members can refresh even when the register summary has not.
    const hasSummary = !staleSummaries.has(slice);
    const sectionTitle = (label, count) => hasSummary ? `${label} / ${count}` : label;
    const closed = isClosed(slice);
    // The record carries the owner, the outcome and the closure, so the write
    // buttons stay out of reach until it is loaded: saving an empty form would
    // erase what the slice already says.
    const ready = state.detail.mode === "ready";
    const locked = state.writePending || recordRefreshRequired || !ready;

    const outcome = fields.outcome;
    const owner = fields.owner;

    return `
      ${inspectorRecord ? "" : '<button class="btn slice-mobile-back mobile-only" type="button" data-slice-action="back">← SLICES</button>'}
      <div class="slice-identity">
        <div>
          <span class="slice-note">SLICE #${slice.sliceId} / ${closed ? "CLOSED" : "ACTIVE"}</span>
          <h2>${escape(slice.name)}</h2>
        </div>
      </div>
      ${state.writeError ? `<p class="slice-status-line" data-state="error">${escape(state.writeError)}</p>` : ""}
      ${state.refreshError ? `<p class="slice-status-line" data-state="error">${escape(state.refreshError)}</p>` : ""}
      <div class="slice-record-fields">
        <div class="slice-field slice-field--outcome">
          <label class="slice-note" for="sliceOutcome">OUTCOME</label>
          <textarea class="filter-input slice-outcome-input" id="sliceOutcome" rows="1" maxlength="${MAX_OUTCOME_LENGTH}" placeholder="One sentence. A slice is done when this is true.">${escape(outcome)}</textarea>
        </div>
        <div class="slice-field slice-field--owner">
          <span class="slice-note">OWNER</span>
          <div><input id="sliceOwner" type="hidden" maxlength="${MAX_OWNER_LENGTH}" value="${escape(owner)}"></div>
        </div>
        <div class="slice-field">
          <label class="slice-note" for="sliceGroup">GROUP</label>
          <select class="filter-select" id="sliceGroup" ${locked ? "disabled" : ""}>${groupOptions(fields.group)}</select>
        </div>
      </div>
      ${inspectorRecord ? "" : `<div class="slice-identity-actions">
        <button class="btn btn--primary" data-slice-action="save" ${locked ? "disabled" : ""}>SAVE</button>
        ${closed
          ? `<button class="btn" data-slice-action="reopen" ${locked ? "disabled" : ""}>REOPEN SLICE</button>`
          : `<button class="btn" data-slice-action="close" ${locked ? "disabled" : ""}>CLOSE SLICE</button>`}
        <button class="btn btn--danger" data-slice-action="delete" ${locked ? "disabled" : ""}>DELETE SLICE</button>
      </div>`}
      <div class="slice-record-shape" role="group" aria-label="Task progress">
        ${hasSummary ? renderShape(slice, { wide: true }) : '<p class="slice-note">MEMBER TOTALS UNAVAILABLE</p>'}
      </div>
      <section class="slice-section">
        <div class="panel-header"><div><span>${sectionTitle("TASKS", taskCount(slice))}</span><button class="btn" data-slice-action="assign" data-slice-kind="task" ${state.writePending ? "disabled" : ""}>+ ASSIGN TASK</button></div></div>
        <label class="slice-note">SORT <nrc-select><select class="filter-select" data-slice-task-sort aria-label="Sort slice tasks"><option value="createdAt" ${taskSort === "createdAt" ? "selected" : ""}>CREATED</option><option value="workOrder" ${taskSort === "workOrder" ? "selected" : ""}>WORK ORDER</option></select></nrc-select></label>
        ${taskSort === "workOrder" ? '<p class="slice-note">DEPENDENCIES FIRST · THEN PRIORITY / DUE / ID. EXTERNAL BLOCKERS AND CYCLES REMAIN UNRESOLVED; UNRESOLVED AND DONE LAST.</p>' : ""}
        ${renderMembers(members)}
        ${members.error ? `<p class="slice-status-line" data-state="error">${escape(members.error)}</p>` : ""}
        ${taskSort === "workOrder" && members.hasMore ? `<button class="btn" data-slice-action="load-more-tasks" ${members.loadingMore || detailLoading ? "disabled" : ""}>${members.loadingMore ? "LOADING…" : "LOAD MORE"}</button>` : ""}
      </section>
      <section class="slice-section">
        <div class="panel-header"><div><span>${sectionTitle("NOTES", slice.notes)}</span><button class="btn" data-slice-action="assign" data-slice-kind="note" ${state.writePending ? "disabled" : ""}>+ ASSIGN NOTE</button></div></div>
        ${renderNotes(notes)}
      </section>
      <section class="slice-section">
        <div class="panel-header"><div><span>${sectionTitle("FILES", slice.files)}</span><button class="btn" data-slice-action="assign" data-slice-kind="file" ${state.writePending ? "disabled" : ""}>+ ASSIGN FILE</button></div></div>
        ${renderFiles(files)}
      </section>
      <section class="slice-section">
        <div class="panel-header"><div><span>${sectionTitle("TICKETS", slice.tickets ?? 0)}</span><button class="btn" data-slice-action="assign" data-slice-kind="ticket" ${state.writePending ? "disabled" : ""}>+ ASSIGN TICKET</button></div></div>
        ${renderTickets(state.tickets)}
      </section>
      <section class="slice-section">
        <div class="panel-header"><div><span>${sectionTitle("REVIEWS", slice.reviews ?? 0)}</span><button class="btn" data-slice-action="assign" data-slice-kind="review" ${state.writePending ? "disabled" : ""}>+ ASSIGN REVIEW</button></div></div>
        ${renderReviews(state.reviews)}
      </section>
      ${inspectorRecord ? `<div class="slice-identity-actions" aria-label="Slice lifecycle">
        <button class="btn" data-slice-action="${closed ? "reopen" : "close"}" ${locked ? "disabled" : ""}>${closed ? "REOPEN" : "CLOSE"} SLICE</button>
        <button class="btn btn--danger" data-slice-action="delete" ${locked ? "disabled" : ""}>DELETE SLICE</button>
      </div>` : ""}
      <p class="slice-footnote">MEMBERS ARE ASSIGNED. A LABEL SAYS WHICH REPOSITORY SOMETHING BELONGS TO; A SLICE SAYS WHICH WORK STREAM IT MOVES.</p>`;
  }

  function renderTickets(tickets) {
    if (!tickets.assets.length) return `<p class="slice-empty">No tickets are assigned to this slice.</p>`;
    const head = `<div class="slice-member-head slice-member--plain slice-member--ticket"><span>ID</span><span>TITLE</span><span>STATUS</span><span>ASSIGNEE</span><span></span></div>`;
    const rows = tickets.assets.map(asset => {
      let metadata = {};
      try { metadata = JSON.parse(asset.preview) || {}; } catch { /* retain ID fallback */ }
      return `<div class="slice-member slice-member--plain slice-member--ticket" data-member-ticket="${asset.assetId}">
        <span class="slice-dim">#${asset.assetId}</span>
        <button type="button" class="slice-member-open" data-member-open="ticket:${asset.assetId}">${escape(metadata.title || `Ticket #${asset.assetId}`)}</button>
        <span class="slice-dim">${escape(metadata.status || "—")}</span>
        <span class="slice-dim">${escape(metadata.assignee || "—")}</span>
        <button type="button" class="btn btn--row" data-slice-unassign="ticket" data-slice-member="${asset.assetId}" ${state.writePending ? "disabled" : ""}>UNASSIGN</button>
      </div>`;
    }).join("");
    return `<div class="slice-members">${head}${rows}</div>`;
  }

  function renderReviews(reviews) {
    if (!reviews.assets.length) return `<p class="slice-empty">No reviews are assigned to this slice.</p>`;
    const head = `<div class="slice-member-head slice-member--plain slice-member--review"><span>ID</span><span>TITLE</span><span>STATUS</span><span>BUILD</span><span></span></div>`;
    const rows = reviews.assets.map(asset => {
      let metadata = {};
      try { metadata = JSON.parse(asset.preview) || {}; } catch { /* retain ID fallback */ }
      const identity = `review:${asset.assetId}`;
      const selected = activeMember?.sliceId === state.detailSliceId && activeMember.open === identity;
      return `<div class="slice-member slice-member--plain slice-member--review${selected ? " slice-member-selected" : ""}" data-member-review="${asset.assetId}">
        <span class="slice-dim">#${asset.assetId}</span>
        <button type="button" class="slice-member-open" data-member-open="${identity}"${selected ? ' aria-current="true"' : ""}>${escape(metadata.title || `Review #${asset.assetId}`)}</button>
        <span class="slice-dim">${metadata.archived ? "ARCHIVED" : metadata.released_at ? "RELEASED" : "DRAFT"}</span>
        <span class="slice-dim">${escape(metadata.build || "—")}</span>
        <button type="button" class="btn btn--row" data-slice-unassign="review" data-slice-member="${asset.assetId}" ${state.writePending ? "disabled" : ""}>UNASSIGN</button>
      </div>`;
    }).join("");
    return `<div class="slice-members">${head}${rows}</div>`;
  }

  function renderMembers(members) {
    if (!members.tasks.length) {
      return `<p class="slice-empty">No tasks are assigned to this slice. Use + ASSIGN TASK to add one.</p>`;
    }
    const head = `<div class="slice-member-head slice-member--task"><span>ID</span><span>PRI</span><span>TITLE</span><span>STATUS</span><span>ASN</span><span>DUE</span><span>BLK</span><span></span></div>`;
    const rows = members.tasks.map((task) => {
      const status = ["backlog", "todo", "inprogress", "done"][task.status] ?? "backlog";
      const blocked = Boolean(task.blockedBy && task.blockedBy !== 0n);
      const identity = `task:${task.id}`;
      const selected = activeMember?.sliceId === state.detailSliceId && activeMember.open === identity;
      // The status a row draws is the control that changes it, so a member is
      // re-statused without opening it. The token and the menu are the task
      // register's, so one task reads the same in both tables.
      return `<div class="slice-member slice-member--task${selected ? " slice-member-selected" : ""}" data-member-task="${task.id}">
        <span class="slice-dim">#${task.id}</span>
        <span class="slice-dim">${window.NRCTasks?.fieldControl?.(task, "priority", { label: "" }) ?? task.priority ?? 0}</span>
        <span class="inline-title"><button type="button" class="slice-member-open" data-member-open="${identity}"${selected ? ' aria-current="true"' : ""}>${escape(task.title || "untitled")}</button>${window.NRCTasks?.fieldControl?.(task, "title", { label: "", rename: true }) || ""}</span>
        <button type="button" class="status-badge task-row-status status-${status}" data-member-status="${task.id}" aria-haspopup="listbox" aria-expanded="false" aria-label="Status ${STATUS_LABEL[status]} — change status">${STATUS_LABEL[status]}</button>
        <span class="slice-dim">${window.NRCTasks?.fieldControl?.(task, "assignee", { label: "" }) ?? escape(task.assignee || "—")}</span>
        <span class="slice-dim">${window.NRCTasks?.fieldControl?.(task, "dueAt", { label: "" }) ?? formatAge(task.dueAt)}</span>
        <span class="${blocked ? "slice-alert" : "slice-dim"}">${window.NRCTasks?.fieldControl?.(task, "blockedBy", { label: "" }) ?? (blocked ? `#${task.blockedBy}` : "—")}</span>
        <button type="button" class="btn btn--row" data-slice-unassign="task" data-slice-member="${task.id}" ${state.writePending ? "disabled" : ""}>UNASSIGN</button>
      </div>`;
    }).join("");
    return `<div class="slice-members">${head}${rows}</div>`;
  }

  function renderNotes(notes) {
    if (!notes.assets.length) return `<p class="slice-empty">No notes are assigned to this slice.</p>`;
    const head = `<div class="slice-member-head slice-member--plain"><span>ID</span><span>TITLE</span><span>AGE</span><span>MOD</span><span></span></div>`;
    const rows = notes.assets.map((asset) => {
      let title = `Note #${asset.assetId}`;
      try {
        const parsed = JSON.parse(asset.preview);
        if (parsed && typeof parsed.title === "string" && parsed.title) title = parsed.title;
      } catch { /* a note without a decodable preview keeps its ID as its title */ }
      const identity = `note:${asset.assetId}`;
      const selected = activeMember?.sliceId === state.detailSliceId && activeMember.open === identity;
      return `<div class="slice-member slice-member--plain${selected ? " slice-member-selected" : ""}" data-member-note="${asset.assetId}">
        <span class="slice-dim">#${asset.assetId}</span>
        <span class="inline-title"><button type="button" class="slice-member-open" data-member-open="${identity}"${selected ? ' aria-current="true"' : ""}>${escape(title)}</button>${window.NRCNotes?.fieldControl?.(asset, "title", { label: "", rename: true }) || ""}</span>
        <span class="slice-dim">${formatAge(asset.createdAt)}</span>
        <span class="slice-dim">${formatAge(asset.updatedAt)}</span>
        <button type="button" class="btn btn--row" data-slice-unassign="note" data-slice-member="${asset.assetId}" ${state.writePending ? "disabled" : ""}>UNASSIGN</button>
      </div>`;
    }).join("");
    return `<div class="slice-members">${head}${rows}</div>`;
  }

  function renderFiles(files) {
    if (!files.assets.length) return `<p class="slice-empty">No files are assigned to this slice.</p>`;
    const head = `<div class="slice-member-head slice-member--file"><span>ID</span><span>TITLE</span><span>CATEGORY</span><span>SIZE</span><span></span></div>`;
    const rows = files.assets.map((asset) => {
      const parsed = fileMetadata(asset);
      const identity = `file:${asset.assetId}`;
      const selected = activeMember?.sliceId === state.detailSliceId && activeMember.open === identity;
      return `<div class="slice-member slice-member--file${selected ? " slice-member-selected" : ""}" data-member-file="${asset.assetId}">
        <span class="slice-dim">#${asset.assetId}</span>
        <button type="button" class="slice-member-open" data-member-open="${identity}"${selected ? ' aria-current="true"' : ""}>${escape(parsed.title)}</button>
        <span class="slice-dim">${escape(parsed.category)}</span>
        <span class="slice-dim">${escape(parsed.size)}</span>
        <button type="button" class="btn btn--row" data-slice-unassign="file" data-slice-member="${asset.assetId}" ${state.writePending ? "disabled" : ""}>UNASSIGN</button>
      </div>`;
    }).join("");
    return `<div class="slice-members">${head}${rows}</div>`;
  }

  function fileMetadata(asset) {
    const parsed = { title: `File #${asset.assetId}`, category: "—", size: "—" };
    try {
      const preview = JSON.parse(asset.preview);
      if (preview && typeof preview.title === "string" && preview.title) parsed.title = preview.title;
      if (preview && typeof preview.category === "string" && preview.category) parsed.category = preview.category;
      if (preview && typeof preview.size === "string" && preview.size) parsed.size = preview.size;
    } catch { /* a file without a decodable preview keeps its ID as its title */ }
    return parsed;
  }

  // ---------------------------------------------------------------------------
  // Keyboard navigation
  // ---------------------------------------------------------------------------
  //
  // The register and the record's member tables are lists like every other list
  // in the client, so the arrow keys walk them and the row that moves is the row
  // that opens. In the register an arrow changes the selection, which is what
  // puts a record on screen; in a member table it opens the adjacent member in
  // the inspector, which is where a member is read.

  function isEditableTarget(target) {
    if (!target) return false;
    const tagName = target.tagName;
    return tagName === "INPUT" || tagName === "TEXTAREA" || tagName === "SELECT" || target.isContentEditable;
  }

  function keyboardActive() {
    const view = document.getElementById("sliceView");
    return window.NRCListNavigation.isKeyboardViewActive(
      window.NRCViewManager?.getActiveView?.(),
      "kanban",
      active(),
      view?.style.display !== "none",
      Boolean(view?.querySelector("[data-slice-id]")),
    );
  }

  // On a phone the register is the surface and the record is a drill-in, so a
  // register that is off screen is not a register the arrows may move.
  function registerVisible() {
    return Boolean(document.querySelector("#sliceView .slice-register")?.getClientRects().length);
  }

  async function selectAdjacentSlice(direction) {
    const rows = Array.from(document.querySelectorAll("#sliceRegisterList [data-slice-id]"));
    let adjacent = window.NRCListNavigation.resolveAdjacent(
      rows,
      state.selected?.toString() ?? null,
      direction,
      (row) => row.dataset.sliceId,
    );
    // A filter can hide the slice the record is open on, and the record stays
    // where the reader left it: the walk enters the drawn rows from there
    // instead of stopping at a selection that is not among them.
    if (adjacent.status === "missing-selection") {
      adjacent = window.NRCListNavigation.resolveAdjacent(rows, null, direction, (row) => row.dataset.sliceId);
    }
    if (adjacent.status !== "target") {
      // The walk reached the end of what is drawn: when the server has more, the
      // next page is asked for so the following keypress has somewhere to go.
      if (adjacent.status === "boundary" && direction > 0) loadMore();
      return false;
    }
    const id = adjacent.row.dataset.sliceId;
    // The guard can decline, and a declined answer leaves the register where it
    // was: the row that would have moved is not focused either.
    if (!(await selectGuarded(id))) return false;
    // The register is re-rendered with the new selection, so the row that moved
    // is read back from the markup instead of reused from the old render.
    const row = document.querySelector(`#sliceRegisterList [data-slice-id="${id}"]`);
    row?.focus({ preventScroll: true });
    row?.scrollIntoView({ block: "nearest" });
    return true;
  }

  function memberOpenIdentity(row) {
    return row?.querySelector(".slice-member-open")?.dataset.memberOpen ?? null;
  }

  function activateMemberRow(row) {
    const opener = row?.querySelector(".slice-member-open");
    if (!opener?.dataset.memberOpen) return false;
    activeMember = { sliceId: state.detailSliceId, open: opener.dataset.memberOpen };
    const record = row.closest?.("#sliceRecord") ?? document.getElementById("sliceRecord");
    record?.querySelectorAll?.(".slice-member-selected").forEach((member) => {
      member.classList.remove("slice-member-selected");
      member.querySelector(".slice-member-open")?.removeAttribute("aria-current");
    });
    row.classList.add("slice-member-selected");
    opener.setAttribute("aria-current", "true");
    return true;
  }

  function memberRows(row) {
    return Array.from(row?.parentElement?.querySelectorAll(":scope > .slice-member") ?? []);
  }

  // Opening a member is one act, whether a click or an arrow key reaches it: the
  // row carries the reference and the inspector is where it opens. The opener
  // takes focus, so the row the reader is in draws the focus outline.
  function openMemberRow(row) {
    const opener = row?.querySelector(".slice-member-open");
    const [kind, id] = (opener?.dataset.memberOpen ?? "").split(":");
    if (!kind || !id) return false;
    activateMemberRow(row);
    opener.focus({ preventScroll: true });
    row.scrollIntoView({ block: "nearest" });
    window.NRCInspector?.openEntity?.({ roomId: 0n, type: kind, id: BigInt(id) });
    return true;
  }

  // One table at a time, the way every other list in the client is walked: the
  // row an arrow starts from is the focused one, or the member the reader last
  // opened when focus is on the record itself. A boundary holds.
  function walkMemberTable(row, direction) {
    const adjacent = window.NRCListNavigation.resolveAdjacent(
      memberRows(row), memberOpenIdentity(row), direction, memberOpenIdentity,
    );
    return adjacent.status === "target" ? openMemberRow(adjacent.row) : false;
  }

  function rememberedMemberRow(record) {
    if (!record || activeMember?.sliceId !== state.detailSliceId) return null;
    const opener = record.querySelector(`.slice-member-open[data-member-open="${CSS.escape(activeMember.open)}"]`);
    return opener?.closest(".slice-member") ?? null;
  }

  function handleKeyboardNavigation(event) {
    if (event.key !== "ArrowDown" && event.key !== "ArrowUp") return;
    if (!keyboardActive()) return;
    if (event.defaultPrevented || event.ctrlKey || event.altKey || event.metaKey || event.shiftKey) return;
    if (isEditableTarget(event.target)) return;
    if (event.target.closest?.("#inspector, [role=dialog], [role=menu], [role=listbox]")) return;
    if (window.NRCLinksUI?.isPickerVisible?.()) return;

    const direction = event.key === "ArrowDown" ? 1 : -1;
    const record = event.target.closest?.("#sliceRecord") ?? null;
    const memberRow = record ? event.target.closest(".slice-member") : null;
    if (memberRow) {
      event.preventDefault();
      walkMemberTable(memberRow, direction);
      return;
    }
    // A click on a member row leaves focus on the record itself, so the arrow
    // reads the member the reader last opened instead of the focused node.
    const remembered = rememberedMemberRow(record);
    if (remembered) {
      event.preventDefault();
      walkMemberTable(remembered, direction);
      return;
    }
    // A key pressed in the record belongs to the record: it holds the slice's
    // own fields and controls, and moving the register's selection from there
    // would take the record away from under the reader.
    if (record || event.target.closest?.(".slice-create-row")) return;
    if (!registerVisible()) return;
    event.preventDefault();
    selectAdjacentSlice(direction);
  }

  // ---------------------------------------------------------------------------
  // Events
  // ---------------------------------------------------------------------------

  function init() {
    window.NRCEdges?.addEdgeChangeListener?.(onEdgeChanged);
    document.addEventListener("nrc:task-changed", ({ detail: { task, reason } }) => {
      if (task.convId !== state.roomId || (reason !== "updated" && reason !== "deleted")) return;
      const affected = invalidateMemberSummary(edgeTargets().Task, task.id, { deleted: reason === "deleted" });
      if (affected) loadDetail();
    });
    const view = document.getElementById("sliceView");
    if (!view) return;

    const handleClick = (event) => {
      const row = event.target.closest("[data-slice-id]");
      if (row) {
        selectGuarded(row.dataset.sliceId);
        return;
      }
      const action = event.target.closest("[data-slice-action]");
      if (action) {
        const slice = selectedSlice();
        switch (action.dataset.sliceAction) {
          case "toggle-group": {
            if (queryText() || state.filters.group) return;
            const id = action.dataset.groupId;
            if (!collapsedGroups.delete(id)) collapsedGroups.add(id);
            render();
            return;
          }
          case "group-menu":
            groupMenu = groupMenu === action.dataset.groupId ? "" : action.dataset.groupId;
            render();
            return;
          case "new-group":
          case "rename-group":
          case "dissolve-group":
            mutateGroup(action.dataset.sliceAction, action.dataset.groupId);
            return;
          case "load-more-tasks":
            loadMoreTasks();
            return;
          case "new":
            state.createOpen = !state.createOpen;
            state.writeError = "";
            render();
            document.getElementById("sliceCreateName")?.focus();
            return;
          case "cancel-create":
            state.createOpen = false;
            render();
            return;
          case "create": {
            const name = document.getElementById("sliceCreateName")?.value ?? "";
            createSlice(name);
            return;
          }
          case "save":
            if (slice) saveRecord();
            return;
          case "close":
            if (slice) closeSlice(slice);
            return;
          case "reopen":
            if (slice) reopenSlice(slice);
            return;
          case "delete":
            if (slice) deleteSlice(slice);
            return;
          case "assign":
            openMemberPicker(action, action.dataset.sliceKind);
            return;
          case "back":
            view.dataset.sliceMobileDetail = "false";
            return;
        }
      }
      const unassign = event.target.closest("[data-slice-unassign]");
      if (unassign) {
        unassignMember(unassign.dataset.sliceUnassign, BigInt(unassign.dataset.sliceMember));
        return;
      }
      // A member's status is a control, and it is matched before the row: the
      // menu belongs to the token, not to the reference the row carries.
      const statusToken = event.target.closest("[data-member-status]");
      if (statusToken) {
        const task = state.members.tasks.find((member) => member.id === BigInt(statusToken.dataset.memberStatus));
        if (task) window.NRCTasks?.openTaskStatusMenu?.(statusToken, task);
        return;
      }
      const member = event.target.closest("[data-member-task], [data-member-note], [data-member-file], [data-member-ticket], [data-member-review]");
      if (member) {
        // A member is a reference to an entity that lives in its own view, so it
        // opens in the inspector like every other reference in the client. The
        // attribute sits on the row, so the whole member is the target and not
        // only its title; UNASSIGN is matched above and keeps its own action.
        openMemberRow(member);
        return;
      }
    };
    const handleSort = (event) => {
      if (!event.target.matches?.("[data-slice-task-sort]")) return;
      setTaskSort(event.target.value);
    };
    view.addEventListener("change", handleSort);
    document.getElementById("sliceRecord")?.addEventListener?.("change", event => {
      if (!view.contains(event.target)) handleSort(event);
    });
    view.addEventListener("click", handleClick);
    document.getElementById("sliceRecord")?.addEventListener?.("click", event => {
      if (inspectorRecord) handleClick(event);
    });
    document.getElementById("inspectorHeader")?.addEventListener?.("click", event => {
      if (inspectorRecord && event.target.closest("#sliceInspectorSave")) handleClick(event);
    });

    view.addEventListener("keydown", (event) => {
      if (event.key !== "Enter") return;
      if (event.target?.id !== "sliceCreateName") return;
      event.preventDefault();
      createSlice(event.target.value);
    });

    // The filter controls live in the register bar the task filters share, so they
    // are bound by id rather than through the slice view. Every change asks the
    // server for the listing again, because the page on screen was folded for the
    // filter it was asked with.
    const ownerFilter = document.getElementById("sliceOwnerFilter");
    ownerFilter?.addEventListener("change", () => {
      setOwnerFilter(ownerFilter.value);
    });
    const projectFilter = document.getElementById("sliceProjectFilter");
    projectFilter?.addEventListener("change", () => {
      setProjectFilter(projectFilter.value);
    });
    const groupFilter = document.getElementById("sliceGroupFilter");
    groupFilter?.addEventListener("change", () => {
      explicitSelection = false;
      state.filters.group = groupFilter.value;
      requestList({ force: true });
    });
    const queryFilter = document.getElementById("sliceQuery");
    queryFilter?.addEventListener("input", () => {
      setQuery(queryFilter.value);
    });

    // The register fills itself as the reader reaches its end.
    view.querySelector(".slice-register")?.addEventListener("scroll", loadMoreNearEnd, { passive: true });

    // Where the focus is, the reader is: an opener reached with Tab anchors its
    // table the same way an opened member does, so the arrows continue there.
    const handleFocus = (event) => {
      const opener = event.target.closest?.(".slice-member-open");
      if (opener?.dataset.memberOpen) {
        activateMemberRow(opener.closest(".slice-member"));
      }
    };
    view.addEventListener("focusin", handleFocus);
    document.getElementById("sliceRecord")?.addEventListener?.("focusin", event => {
      if (inspectorRecord) handleFocus(event);
    });

    document.addEventListener("keydown", handleKeyboardNavigation);
  }

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  function ensureLoaded() {
    if (active()) requestList();
  }

  function isActive() {
    return active();
  }

  function onRoomSwitch() {
    summaryMembership = null;
    taskSort = "createdAt";
    ++selectionGeneration;
    ++detailGeneration;
    explicitSelection = false;
    detailLoading = false;
    recordRefreshRequired = false;
    retainedSlice = null;
    state.selected = null;
    state.detailSliceId = null;
    state.detail = { mode: "idle", error: "" };
    state.members = { mode: "idle", tasks: [] };
    state.notes = { mode: "idle", assets: [] };
    state.files = { mode: "idle", assets: [] };
    state.tickets = { mode: "idle", assets: [] };
    state.reviews = { mode: "idle", assets: [] };
    activeMember = null;
    state.createOpen = false;
    state.refreshError = "";
    state.cursor = null;
    state.hasMore = false;
    state.loadingMore = false;
    state.pageError = "";
    cancelHeadlessReads();
    // The owners of the previous workspace's listing are not the owners of this
    // one's, so the filter's options start over with it.
    completeOwners = []; ownerError = "";
    noteProjects = []; projectError = "";
    requestList({ force: true });
  }

  function disconnect() {
    summaryMembership = null;
    const selected = selectedSlice();
    if (selected) staleSummaries.add(selected);
    groupLoad = null;
    groupPending = false;
    ++ownerGeneration;
    ++selectionGeneration;
    ++detailGeneration;
    recordRefreshRequired = true;
    detailLoading = false;
    if (pendingList) {
      clearTimeout(pendingList.timer);
      pendingList.settle?.(false);
      pendingList = null;
    }
    cancelHeadlessReads();
    // A reconnect starts a new conversation with the server, so the next listing
    // is announced even if it happens to carry the same slices.
    listSignature = null;
    state.mode = state.slices.length ? state.mode : "idle";
    state.loadingMore = false;
    state.writePending = false;
    render();
  }

  function setIncludeClosed(value) {
    if (state.includeClosed === value) return;
    explicitSelection = false;
    state.includeClosed = value;
    requestList({ force: true });
  }

  init();

  window.NRCSlices = {
    requestList,
    // A page of the register: the next one is asked for as the reader reaches the
    // end of the drawn rows, and `loadMore` is the same request a caller can drive.
    loadMore,
    loadMoreNearEnd,
    invalidate,
    handleSliceList,
    select,
    // The guarded selection is the interactive one, and `recordDirty` is what it
    // reads: both are exposed so a test can drive the question without a click.
    selectGuarded,
    recordDirty,
    showInspector,
    refreshInspector,
    clearInspector,
    confirmDiscardRecordEdits,
    isActive,
    ensureLoaded,
    setIncludeClosed,
    getIncludeClosed: () => state.includeClosed,
    // The shared RESET and the filter controls drive one write path.
    setOwnerFilter,
    setProjectFilter,
    syncProjectFilter,
    setQuery,
    resetFilters,
    getFilters: () => ({ ...state.filters }),
    filterActive,
    // A derived view (the attention register) folds a whole filtered listing
    // without touching the register's window: `readAll` walks its pages.
    readAll,
    getState: () => state,
    setTaskSort,
    loadMoreTasks,
    getTaskSort: () => taskSort,
    selectedSlice,
    render,
    renderShape,
    onRoomSwitch,
    disconnect,
    // Exposed for tests and for the slice record's own controls; a slice is the
    // only place membership is written, so the task list never assigns.
    assignMembers,
    unassignMember,
    openMemberPicker,
    createSlice,
    saveRecord,
    closeSlice,
    reopenSlice,
    deleteSlice,
    onAssetChanged,
    onAssetDeleted,
    onEdgeChanged,
    // The task register confirms a move through this module, so a member table
    // keeps the status the server answered with even when the move took the task
    // out of the partial task cache.
    onTaskMoved,
    isClosed,
    openCount,
    taskCount,
    memberCount,
    memberRefs,
  };
})();
