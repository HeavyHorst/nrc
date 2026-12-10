// Shared customer tasks are separate from the internal workspace task register.
(() => {
  const panel = document.getElementById('projectsPanel');
  if (!panel) return;
  const controls = document.getElementById('projectControls');
  const register = document.getElementById('projectRegister');
  const notice = document.getElementById('projectsStatus');
  const statuses = ['OPEN', 'IN PROGRESS', 'DONE'];
  let project, page, pending, listPage = {}, listCursor = '', tab = 'Tasks', urgentOnly = false;
  let groups = [];
  let assigneeNames = new Map();
  const collapsed = new Set();
  const master = document.getElementById('projectRows');
  const inspector = document.getElementById('projectInspector');
  const readers = new Map();
  const seenKey = (projectId, taskId) => JSON.stringify(['project-comments', currentWorkspaceId, myNickname, projectId, taskId]);
  const sessionSeen = new Map();
  function seen(projectId, taskId) {
    const key = seenKey(projectId, taskId);
    try { return localStorage.getItem(key) || sessionSeen.get(key) || ''; } catch { return sessionSeen.get(key) || ''; }
  }
  function observeComments(node, projectId, taskId, last) {
    if (!last) return;
    const key = seenKey(projectId, taskId);
    const observer = new IntersectionObserver(entries => {
      if (!node.isConnected || !entries.some(entry => entry.isIntersecting) || document.hidden || !document.hasFocus()) return;
      observer.disconnect();
      if (key !== seenKey(projectId, taskId) || BigInt(seen(projectId,taskId) || 0) >= BigInt(last)) return;
      sessionSeen.set(key,last);try {localStorage.setItem(key,last);} catch {}
      document.dispatchEvent(new Event('nrc:project-read'));
    });
    observer.observe(node);
  }

  function button(label, fn, primary = false) {
    const b = document.createElement('button');
    b.type = 'button'; b.className = primary ? 'btn btn--primary' : 'btn'; b.textContent = label;
    b.onclick = fn;
    return b;
  }

  function send(fields,id) {
    const data = new TextEncoder().encode(JSON.stringify(fields));
    const frame = new DataView(new ArrayBuffer(6 + data.length));
    frame.setUint16(0, Opcode.C_CustomerProject);
    new Uint8Array(frame.buffer, 2, data.length).set(data);
    frame.setUint32(data.length + 2, id);
    sendPacket(frame.buffer);
  }
  function readPage(fields) {
    if(!serverReady || ws?.readyState !== WebSocket.OPEN) return Promise.reject(Error('offline'));
    const id=getRpcCorrelationId();
    return new Promise((resolve,reject)=>{
      const timer=setTimeout(()=>{readers.delete(id);reject(Error('project read timeout'));},15000);
      readers.set(id,(result,error)=>{clearTimeout(timer);if(error || result?.status!=='ok') reject(Error(error || (result?.status==='conflict' ? 'Task changed. Refresh before assigning.' : `Project request refused: ${result?.status}`)));else resolve(result);});
      send(fields,id);
    });
  }
  async function work(fields,cancelled) {
    let cursor=''; const rows=[];
    do {
      if(cancelled()) throw Error('cancelled');
      const page=await readPage({...fields,cursor});
      rows.push(...(page.work || []));cursor=page.cursor;
    } while(cursor);
    return rows;
  }
  function request(fields, done, failed) {
    if (pending) return;
    if (!serverReady || ws?.readyState !== WebSocket.OPEN) { notice.textContent = 'OFFLINE'; failed?.('OFFLINE'); return; }
    const id = getRpcCorrelationId();
    pending = {id, done, failed, timer: setTimeout(() => settle(id, null, 'UNCONFIRMED · REFRESH BEFORE RETRYING'), 15000)};
    notice.textContent = 'WAITING'; panel.inert = true;
    send(fields,id);
  }

  function settle(id, result, error) {
    if(readers.has(id)){readers.get(id)(result,error);readers.delete(id);return true;}
    if (!pending || pending.id !== id) return false;
    const {done, failed, timer} = pending;
    clearTimeout(timer); pending = null; panel.inert = false;
    if (error || result?.status !== 'ok') {notice.textContent = error || `REQUEST REFUSED: ${result?.status}`; failed?.(notice.textContent);}
    else done(result);
    return true;
  }

  function load(next = project, cursor = '', urgent = !!next && next.id === project?.id && urgentOnly, then) {
    if (next && !Number.isInteger(next.open_count)) {notice.textContent='SERVER UPDATE REQUIRED FOR PROJECT DETAILS'; return;}
    const accept = result => {
      const changed = next?.id !== project?.id;
      const previous = project?.id;
      if (changed) {tab = 'Tasks'; collapsed.clear();}
      if (!next) {listPage = result; listCursor = cursor;}
      urgentOnly = urgent;
      project = next; page = result; render();
      if (changed) {
        const selected = Array.from(master.querySelectorAll('[data-project-id]')).find(el => el.dataset.projectId === (next?.id || previous));
        (next && !master.offsetWidth ? inspector.querySelector('.nav-tab') : selected)?.focus();
      }
      then?.();
    };
    if (!next) return request({op:'list',cursor},accept);
    request({op:'tasks',project_id:next.id,cursor,urgent_only:urgent},result => readGroups(next.id,() => {
      assigneeNames = new Map();
      if (!result.tasks?.length) return accept(result);
      readRows('assignees',next.id,'people',rows => {
        assigneeNames = new Map(rows.map(person => [person.key,person.name]));
        accept(result);
      });
    }));
  }

  function readRows(op,project_id,key,done,cursor='',rows=[]) {
    request({op,project_id,cursor},result => {
      rows.push(...(result[key] || []));
      if (result.cursor) readRows(op,project_id,key,done,result.cursor,rows); else done(rows);
    });
  }
  function people(op,done) {readRows(op,project.id,'people',done);}
  function readGroups(id,done) {readRows('groups',id,'groups',rows => {groups=rows; done();});}

  function createProject() {
    const view = window.NRCModal.create({title:'NEW CUSTOMER PROJECT'});
    const form = node('form','detail-edit-section');
    const companyField = node('label','detail-edit-field');
    const companyHost = node('nrc-select'), company = node('select','task-detail-select');
    company.name = 'company_id'; company.disabled = true;
    company.setAttribute('data-custom-select-portal','');
    company.setAttribute('data-custom-select-wrap','');
    company.setAttribute('data-custom-select-search-placeholder','SEARCH COMPANIES…');
    company.add(new Option('Choose company…',''));
    companyHost.append(company); companyField.append(node('span','detail-edit-label','COMPANY'),companyHost);
    const titleField = node('label','detail-edit-field'), title = node('input','nrc-dialog-input');
    title.name = 'title'; title.required = true; title.maxLength = 256;
    titleField.append(node('span','detail-edit-label','TITLE'),title); form.append(companyField,titleField);
    const status = node('div','nrc-dialog-message'); status.setAttribute('role','status');
    const save = button('SAVE',null,true); save.type = 'submit'; save.disabled = true;
    const cancel = button('CANCEL',() => view.cancel()); cancel.className = 'btn btn--ghost';
    const retry = button('RETRY',() => loadCompanies()); retry.hidden = true;
    view.panel.insertBefore(form,view.actions);
    form.append(status,retry,view.actions); view.actions.append(cancel,save);
    company.onchange = () => {save.disabled = !company.value;};
    async function loadCompanies() {
      retry.hidden = true; status.textContent = 'LOADING COMPANIES…';
      try {
        const result = await window.NRCAssets.requestAllAssets(0n,window.NRCAssets.AssetType.CustomerCompany,{isCancelled:() => !form.isConnected});
        if (!form.isConnected) return;
        const companies = result.assets.flatMap(asset => {
          try {const data = JSON.parse(asset.preview); return data.version === 1 && typeof data.title === 'string' && !data.archived ? [{id:String(asset.assetId),title:data.title}] : [];}
          catch {return [];}
        }).sort((a,b) => a.title.localeCompare(b.title));
        for (const item of companies) company.add(new Option(`${item.title} · #${item.id}`,item.id));
        company.disabled = !companies.length;
        status.textContent = companies.length ? '' : 'NO AVAILABLE COMPANIES';
      } catch {
        if (!form.isConnected) return;
        status.textContent = 'COULD NOT LOAD COMPANIES'; retry.hidden = false;
      }
    }
    let busy = false;
    view.canClose = () => !busy;
    form.onsubmit = event => {
      event.preventDefault();
      if (busy || save.disabled) return;
      busy = true; form.inert = true; status.textContent = 'WAITING';
      request({...Object.fromEntries(new FormData(form)),op:'create'},() => {
        view.close(); document.dispatchEvent(new Event('nrc:project-changed')); refresh();
      },message => {
        busy = false; form.inert = false; status.textContent = message;
        if (message.startsWith('UNCONFIRMED')) company.disabled = true;
        save.disabled = message.startsWith('UNCONFIRMED') || !company.value;
      });
    };
    view.show(); loadCompanies();
  }

  function editor(kind, task, choices, commentCursor='', groupId='0') {
    if (kind === 'create') return createProject();
    const staff = kind === 'staff_add' || kind === 'staff_remove';
    if (!choices && (kind === 'task' || staff)) return people(kind === 'staff_add' ? 'directory' : 'assignees', rows => editor(kind, task, rows, commentCursor, groupId));
    register.querySelector('form')?.remove();
    const revision = task?.revision;
    const form = document.createElement('form'); form.className = 'task-detail';
    const field = (label, name, type, value = '') => {
      const wrap = document.createElement('label'); wrap.className = 'detail-edit-field';
      const caption = document.createElement('span'); caption.className = 'detail-edit-label'; caption.textContent = label;
      const el = document.createElement(type === 'select' ? 'select' : type === 'textarea' ? 'textarea' : 'input'); el.name = name;
      if (el.tagName === 'INPUT') el.type = type;
      if (name === 'status') statuses.forEach((s,i) => el.add(new Option(s, String(i))));
      if (name === 'group_id') {
        el.add(new Option('UNGROUPED','0'));
        for (const group of groups) el.add(new Option(group.title,group.id));
      }
      if (name === 'assignee') {
        el.add(new Option(staff ? 'Select a colleague' : 'Unassigned', ''));
        for (const person of choices) if (!staff || person.key.startsWith('nrc:')) el.add(new Option(person.name, person.key));
      }
      if (type === 'checkbox') el.checked = !!value; else el.value = value;
      el.className = 'filter-input'; wrap.append(caption, el); form.append(wrap); return el;
    };
    const heading = document.createElement('h3'); heading.textContent = ({grant:'GRANT PROJECT ACCESS',revoke:'REVOKE PROJECT ACCESS',task:'SHARED TASK · CUSTOMER VISIBLE',staff_add:'ADD PROJECT STAFF',staff_remove:'REMOVE PROJECT STAFF'})[kind]; form.append(heading);
    if (kind === 'grant') field('PORTAL ACCOUNT ID','account_id','text').required = true;
    else if (staff) field('COLLEAGUE','assignee','select').required=true;
    else {const title = field('TITLE','title','text',task?.title); title.maxLength=256; title.required=true;}
    if (kind === 'task') {
      if (groups.length) field('GROUP','group_id','select',task?.group_id || groupId);
      field('DESCRIPTION','description','textarea',task?.description).maxLength = 4096;
      field('ASSIGNEE','assignee','select',task?.assignee);field('DUE DATE','due_date','date',task?.due_date);
      field('TAGS (COMMA-SEPARATED)','tags','text',(task?.tags || []).join(', '));
      if (task) field('STATUS','status','select',String(task.status));
      field('URGENT','urgent','checkbox',task?.urgent);
    }
    const save = button('SAVE', null, true); save.type = 'submit';
    form.append(save, button('CANCEL', () => form.remove()));
    if (project) inspector.querySelector('header').after(form); else master.prepend(form);
    if (task) {
      const thread = document.createElement('section'); form.append(thread);
      const read = (cursor = '') => request({op:'comments',project_id:project.id,task_id:task.id,cursor}, result => {
        thread.replaceChildren();
        const title=document.createElement('h3'); title.textContent='SHARED COMMENTS'; thread.append(title);
        for (const comment of result.comments || []) { const line=document.createElement('p'); line.textContent=`${comment.author}: ${comment.body}`; thread.append(line); observeComments(line,project.id,task.id,comment.id); }
        if (result.cursor) thread.append(button('NEXT COMMENTS', () => read(result.cursor)));
        const input=document.createElement('textarea'); input.maxLength=4096; input.setAttribute('aria-label','Shared comment');
        thread.append(input, button('POST COMMENT', () => { if(input.value.trim()) request({op:'comment_add',project_id:project.id,task_id:task.id,description:input.value}, () => read(cursor)); }));
        const scope={project_id:project.id,task_id:task.id};
        request({...scope,op:'links'}, links => {
          const group=document.createElement('section'); thread.append(group);
          const heading=document.createElement('h3'); heading.textContent='LINKED RECORDS'; group.append(heading);
          const changed = kind => {inspector.querySelector(`[data-project-links="${kind}"]`)?.dispatchEvent(new Event('refresh')); read(cursor);};
          for(const link of links.links || []) group.append(button(`${link.kind} #${link.id} · UNLINK`,()=>request({...scope,op:'unlink',kind:link.kind,target_id:link.id},()=>changed(link.kind))));
          for (const kind of ['ticket','review']) group.append(linkButton(kind,scope,()=>changed(kind)));
          request({...scope,op:'files'},files=>{
            const heading=document.createElement('h3');heading.textContent='ATTACHMENTS';thread.append(heading);
            for(const f of files.files || []) thread.append(button(f.filename,()=>downloadAttachment(f.file_id,f.filename)));
            const file=document.createElement('input');file.type='file';file.setAttribute('aria-label','Attachment');thread.append(file,button('ATTACH FILE',async()=>{
              if(!file.files.length || panel.inert)return;panel.inert=true;
              try {const f=await uploadFile(file.files[0]);panel.inert=false;request({...scope,op:'attach',file_id:f.fileId,filename:f.filename,size:Number(f.size)},()=>read(cursor));}catch(e){panel.inert=false;notice.textContent=e.message;}
            }));notice.textContent=project.title;
          });
        });
        notice.textContent=project.title;
      });
      read(commentCursor);
    }
    form.querySelector('input')?.focus();
    form.onsubmit = event => {
      event.preventDefault();
      const values = Object.fromEntries(new FormData(form));
      if (kind === 'task') { values.status = Number(values.status || 0); values.urgent = !!values.urgent; values.tags = values.tags.split(',').map(t => t.trim()).filter(Boolean); }
      const op = kind !== 'task' ? kind : task ? 'task_update' : 'task_create';
      request({...values, op, project_id:project?.id, task_id:task?.id, if_revision:revision}, () => {document.dispatchEvent(new Event('nrc:project-changed'));refresh();});
    };
  }

  function node(tag, cls, text) {
    const el = document.createElement(tag);
    if (cls) el.className = cls;
    if (text !== undefined) el.textContent = text;
    return el;
  }

  function progress(item) {
    const counts = [item.open_count, item.active_count, item.done_count];
    const summary = counts.map((count,i) => `${statuses[i]}: ${count}`).join(' · ');
    const shape = node('div','slice-bar-group');
    shape.setAttribute('role','img'); shape.setAttribute('aria-label',summary); shape.title = summary;
    const bar = node('div',counts.some(Boolean) ? 'slice-bar' : 'slice-bar slice-bar--empty');
    counts.forEach((count,i) => {
      if (!count) return;
      const seg = node('span',`slice-bar-seg slice-bar-seg--${['todo','inprogress','done'][i]}`);
      seg.style.setProperty('--slice-share',count);
      const label = node('span','slice-bar-count',count); label.dataset.digits = String(count).length;
      seg.append(label); bar.append(seg);
    });
    shape.append(bar); return shape;
  }

  function refresh() {
    if (!project) return load(null,listCursor);
    request({op:'list', cursor:listCursor}, result => {
      listPage = result;
      load(result.projects?.find(p => p.id === project.id) || null);
    });
  }

  function section(label, ...actions) {
    const block = node('section','customer-section'); block.setAttribute('aria-label',label);
    const header = node('header','panel-header header-register filter-register');
    const identity = node('div','header-register-identity-row'); identity.append(node('span','header-register-title',label));
    const controls = node('div','header-register-control-row'); controls.append(node('div','header-control-scroll'));
    for (const action of actions) {
      if (action.className.includes('btn--primary')) action.className += ' header-create-action';
      action.className += ' header-operation header-register-control'; controls.append(action);
    }
    header.append(identity,controls);
    block.append(header); inspector.append(block); return block;
  }

  function render() {
    controls.replaceChildren(); master.replaceChildren(); inspector.replaceChildren();
    register.dataset.selected = String(!!project); inspector.hidden = !project;
    const refreshAction = button('REFRESH',refresh);
    refreshAction.className = 'btn header-operation header-register-control';
    controls.append(node('div','header-control-scroll'),refreshAction);
    if (listPage.projects?.some(item=>!Number.isInteger(item.open_count))) {
      notice.textContent='SERVER UPDATE REQUIRED FOR PROJECT DETAILS'; return;
    }
    if (!project) {
      const createAction = button('+ PROJECT',() => editor('create'),true);
      createAction.className = 'btn btn--primary header-operation header-register-control header-create-action';
      controls.append(createAction);
    }
    const projects = listPage.projects || [];
    notice.textContent = `${projects.length} PROJECT${projects.length === 1 ? '' : 'S'}${listPage.cursor ? ' · MORE AVAILABLE' : ''}`;
    for (const item of projects) {
      const open = button('', () => request({op:'list',cursor:listCursor},result=>{
        listPage=result; load(result.projects?.find(p=>p.id===item.id) || null);
      })); open.className = 'slice-row'; open.dataset.projectId = item.id;
      open.setAttribute('aria-label',item.title); open.setAttribute('aria-pressed',String(project?.id === item.id));
      const copy = node('span','slice-row-copy'), head = node('span','slice-row-head');
      const total = item.open_count + item.active_count + item.done_count;
      head.append(node('strong','slice-row-title',item.title),node('span','slice-row-count',`${total} TASK${total === 1 ? '' : 'S'}`));
      const meta = node('span','slice-row-meta',`COMPANY #${item.company_id} · ${item.done_count} / ${total} DONE`);
      meta.id = `project-meta-${item.id}`; const shape = progress(item); shape.id = `project-progress-${item.id}`;
      open.setAttribute('aria-describedby',`${meta.id} ${shape.id}`); copy.append(head,shape,meta); open.append(copy); master.append(open);
    }
    if (!projects.length) master.append(node('p','slice-register-footnote','NO PROJECTS'));
    if (listPage.cursor) master.append(button('NEXT PROJECTS', () => load(null,listPage.cursor)));
    if (!project) return;
    const header = node('header','panel-header inspector-matrix-header');
    const identity = node('div','inspector-identity-row');
    const title = node('span','header-text',project.title); title.title = project.title;
    identity.append(node('span','identity-reference',`PROJECT #${project.id}`),title);
    const modes = node('div','inspector-mode-row');
    const tabs = node('nav','tab-group inspector-view-cell'); tabs.setAttribute('aria-label','Project sections');
    for (const name of ['Tasks','People & Access']) {
      const control = button(name, () => { tab = name; render(); inspector.querySelector('.nav-tab.active').focus(); });
      control.className = `btn nav-tab${tab === name ? ' active' : ''}`;
      control.setAttribute('aria-label',name); control.setAttribute('aria-pressed', String(tab === name)); tabs.append(control);
    }
    const back = button('BACK', () => load(null,listCursor));
    back.className = 'btn header-operation inspector-back inspector-matrix-control';
    back.title = 'Return to project list'; back.setAttribute('aria-label','Return to project list');
    modes.append(back,tabs); header.append(identity,modes); inspector.append(header);
    if (tab !== 'Tasks') {
      const group = section('PEOPLE & ACCESS',button('GRANT ACCESS', () => editor('grant')),
        button('ADD STAFF', () => editor('staff_add')), button('REMOVE STAFF', () => editor('staff_remove')));
      people('assignees', rows => {
        group.append(node('p','customer-meta',`${rows.length} PEOPLE`));
        for (const person of rows) {
          const portal = person.key.startsWith('portal:');
          const account = portal ? BigInt(`0x${person.key.slice(7)}`).toString() : '';
          const row = node('div','project-person',`${person.name} · ${portal ? `PORTAL #${account}` : 'STAFF'}`);
          if (portal) {
            const revoke = button('REVOKE ACCESS',async()=>{
              if (await window.NRCDialog.confirm(`Revoke access for ${person.name} (portal #${account})?`,{title:'REVOKE PROJECT ACCESS',confirmLabel:'Revoke'}) && row.isConnected)
                request({op:'revoke',project_id:project.id,account_id:account},refresh);
            });
            revoke.className = 'btn btn--row btn--danger'; row.append(revoke);
          }
          group.append(row);
        }
        notice.textContent = project.title;
        inspector.querySelector('.nav-tab.active').focus();
      });
      return;
    }
    const urgent = button('URGENT ONLY', () => load(project,'',!urgentOnly));
    if (urgentOnly) urgent.className += ' active';
    urgent.setAttribute('aria-pressed',String(urgentOnly));
    const group = section('TASKS',urgent,button('+ GROUP',() => changeGroup('group_create')),button('+ TASK',() => editor('task'),true));
    group.append(progress(project),node('p','customer-meta',`OPEN ${project.open_count} · IN PROGRESS ${project.active_count} · DONE ${project.done_count}`));
    if (groups.length) renderGroups(group); else renderTasks(group,page.tasks || []);
    if (page.cursor) group.append(button('NEXT PAGE', () => load(project,page.cursor)));
    for (const kind of ['ticket','review']) renderLinks(kind);
  }

  async function changeGroup(op,group) {
    const project_id=project.id;
    let title='';
    if (op === 'group_delete') {
      if (!await window.NRCDialog.confirm(`Dissolve “${group.title}”? Its tasks will remain in UNGROUPED.`,{title:'DISSOLVE GROUP',confirmLabel:'Dissolve'})) return;
    } else {
      title=(await window.NRCDialog.prompt('Group name:',{title:group?'RENAME GROUP':'NEW GROUP',initialValue:group?.title || ''}))?.trim();
      if (!title) return;
    }
    if (project?.id === project_id) request({op,project_id,group_id:group?.id || '0',title},refresh);
  }

  function renderGroups(host) {
    const ungrouped={id:'0',title:'UNGROUPED'};
    for (const field of ['open_count','active_count','done_count']) ungrouped[field]=Math.max(0,project[field]-groups.reduce((sum,g)=>sum+g[field],0));
    const byGroup=new Map();
    for (const task of page.tasks || []) {
      const id=task.group_id || '0';
      if (!byGroup.has(id)) byGroup.set(id,[]);
      byGroup.get(id).push(task);
    }
    for (const [status,field] of ['open_count','active_count','done_count'].entries())
      ungrouped[field]=Math.max(ungrouped[field],(byGroup.get('0') || []).filter(task=>task.status===status).length);
    for (const group of [...groups,ungrouped]) {
      const total=group.open_count+group.active_count+group.done_count;
      if (group.id==='0' && !total) continue;
      const block=node('section','slice-group'), head=node('div','slice-group-head'), body=node('div');
      body.id=`project-group-${group.id}`;
      const toggle=button('',()=>{if(collapsed.has(group.id)) collapsed.delete(group.id); else collapsed.add(group.id); sync();});
      toggle.className='btn btn--ghost'; toggle.setAttribute('aria-controls',body.id);
      function sync() {body.hidden=collapsed.has(group.id); toggle.textContent=`${body.hidden?'▸':'▾'} ${group.title}`; toggle.setAttribute('aria-expanded',String(!body.hidden));}
      sync(); head.append(toggle,node('span','slice-row-count',`${group.done_count} / ${total} DONE`));
      const add=button('+ TASK',()=>editor('task',undefined,undefined,'',group.id)); add.className += ' header-operation'; add.setAttribute('aria-label',`+ TASK IN ${group.title}`); head.append(add);
      block.append(head);
      if(group.id!=='0') {
        const actions=node('div','slice-group-actions'); actions.hidden=true;
        const menu=button('⋯',()=>{actions.hidden=!actions.hidden;menu.setAttribute('aria-expanded',String(!actions.hidden));});
        menu.className='btn btn--ghost'; menu.setAttribute('aria-label',`Actions for ${group.title}`); menu.setAttribute('aria-expanded','false');
        const dissolve=button('DISSOLVE',()=>changeGroup('group_delete',group)); dissolve.className='btn btn--danger header-operation';
        const rename=button('RENAME',()=>changeGroup('group_rename',group)); rename.className += ' header-operation';
        actions.append(rename,dissolve); head.append(menu); block.append(actions);
      }
      block.append(body); body.append(progress(group));
      const tasks=byGroup.get(group.id) || [];
      if(tasks.length) renderTasks(body,tasks); else body.append(node('p','customer-meta','NO MATCHING TASKS ON THIS PAGE'));
      host.append(block);
    }
  }

  function linkButton(kind,scope,changed) {
    const anchor=button(`LINK ${kind.toUpperCase()}`,()=>window.NRCLinksUI.openEntityPicker({
      anchor,sourceEntity:{convId:0n},kinds:[kind==='review'?'review-run':kind],relation:{value:1,label:'LINK TO'},
      onSelect:async item=>{await readPage({...scope,op:scope.task_id?'link':'project_link',kind,target_id:String(item.id)});changed();},
    }));
    return anchor;
  }

  function bindRow(row,open) {
    row.onclick = event => {if (!event.target.closest('button,nrc-inline-field')) open.click();};
    open.onkeydown = event => {
      if (!['ArrowDown','ArrowUp'].includes(event.key) || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
      event.preventDefault(); event.stopPropagation();
      const next=window.NRCListNavigation.resolveAdjacent(row.parentElement.rows,row,event.key==='ArrowDown'?1:-1,r=>r);
      if(next.status==='target') next.row.querySelector('.task-row-open').focus();
    };
  }

  function renderLinks(kind) {
    const label = kind.toUpperCase(), scope = {project_id:project.id,kind};
    const group = section(`${label}S`,linkButton(kind,scope,()=>read())), rows = node('div'); group.append(rows);
    group.dataset.projectLinks = kind; group.addEventListener('refresh', () => read());
    let revision = 0;
    async function read(cursor = '') {
      const current = ++revision;
      rows.replaceChildren(node('p','customer-meta','LOADING…'));
      try {
        const result = await readPage({...scope,op:'project_links',cursor});
        if (current !== revision) return;
        rows.replaceChildren();
        const table = node('table','task-table ticket-table project-links');
        table.setAttribute('aria-label',`Linked ${kind}s`);
        const header = table.createTHead().insertRow();
        const hasDirect = result.links?.some(link => link.direct);
        for (const name of ['ID','TITLE','STATUS',...(kind === 'ticket' ? ['ASSIGNEE'] : []),'LINKED VIA',...(hasDirect ? ['ACTION'] : [])]) {
          const th = node('th','',name); th.scope = 'col'; header.append(th);
        }
        const body = table.createTBody();
        if (result.links?.length) rows.append(table);
        for (const link of result.links || []) {
          const line = body.insertRow();
          const badge = kind === 'ticket' ? node('span','ticket-status',window.NRCTickets.statusLabels[link.status] || link.status) : node('span','review-run-state',link.status.toUpperCase());
          badge.dataset.status = link.status;
          const open = button(link.title, async () => {
            if (kind === 'ticket') return window.NRCTickets.open('',link.id);
            try {
              const {run}=await window.NRCReviews.request('run_get',{run_id:link.id});
              if (line.isConnected) await window.NRCInspector.openEntity({type:'review',id:BigInt(run.form_id),runId:run.id});
            } catch(error) {notice.textContent=error.message;}
          });
          open.className = 'task-row-open';
          line.insertCell().textContent = `#${link.id}`;
          line.insertCell().append(open);
          line.insertCell().append(badge);
          if (kind === 'ticket') assigneeCell(line, {
            key:`project-ticket-assignee-${link.id}`, name:'Ticket assignee', value:link.assignee || '', display:link.assignee || 'Unassigned',
            ...window.NRCTickets.assigneeField,
            save:async value => {await window.NRCTickets.assign(link.id,link.assignee || '',value.trim()); await read(cursor);},
          });
          line.insertCell().textContent = [link.direct && 'DIRECT',link.task_count && `${link.task_count} TASK${link.task_count === 1 ? '' : 'S'}`].filter(Boolean).join(' · ');
          if (hasDirect) {
            const cell = line.insertCell();
            cell.className = 'project-link-action';
            if (link.direct) {
              const unlink = button('REMOVE DIRECT LINK', () => request({...scope,op:'project_unlink',target_id:link.id},()=>read()));
              unlink.className = 'btn btn--row'; cell.append(unlink);
            }
          }
          bindRow(line,open);
        }
        if (!result.links?.length) rows.append(node('p','customer-meta',`NO LINKED ${label}S`));
        if (result.cursor) rows.append(button(`NEXT ${label}S`, () => read(result.cursor)));
      } catch {if (current === revision) rows.replaceChildren(node('span','customer-meta',`COULD NOT LOAD ${label}S`),button('RETRY',() => read(cursor)));}
    }
    read();
  }

  function assigneeCell(row, field) {
    const cell = row.insertCell();
    cell.className = 'customer-meta';
    cell.innerHTML = window.NRCDetailUI.inlineField(field);
  }

  function renderTasks(host,rows) {
    const table = node('table','project-task-list');
    const head = table.createTHead().insertRow();
    for (const name of ['TASK','STATUS','ASSIGNEE','URGENT','TAGS']) {
      const th=document.createElement('th'); th.scope='col'; th.textContent=name; head.append(th);
    }
    const body = table.createTBody();
    for (const item of rows) {
      const row=body.insertRow(), open = button(item.title, () => editor('task',item));
      open.className = 'task-row-open'; row.insertCell().append(open);
      bindRow(row,open);
      row.insertCell().append(node('span',`status-badge status-${['todo','inprogress','done'][item.status]}`,statuses[item.status]));
      const projectId = project.id;
      assigneeCell(row, {
        key:`project-task-assignee-${item.id}`, name:'Project task assignee', value:item.assignee || '',
        display:item.assignee ? assigneeNames.get(item.assignee) || 'Name unavailable' : 'Unassigned',
        options:() => [{value:'',label:'Unassigned'},...Array.from(assigneeNames,([value,label]) => ({value,label}))],
        save:async assignee => {
          const {title,description,status,urgent,tags,due_date,group_id} = item;
          await readPage({op:'task_update',project_id:projectId,task_id:item.id,if_revision:item.revision,title,description,status,urgent,tags:tags || [],due_date,group_id,assignee});
          item.assignee = assignee; item.revision = String(BigInt(item.revision) + 1n);
          document.dispatchEvent(new Event('nrc:project-changed'));
        },
      });
      row.insertCell().textContent=item.urgent ? 'URGENT' : '–'; row.insertCell().textContent=(item.tags || []).join(', ');
    }
    host.append(table);
    if (!rows.length) host.append(node('p','customer-meta','NO MATCHING TASKS'));
  }

  master.onkeydown = event => {
    if (!['ArrowUp','ArrowDown'].includes(event.key) || !event.target.dataset.projectId) return;
    const rows = Array.from(master.querySelectorAll('[data-project-id]'));
    event.preventDefault(); rows[rows.indexOf(event.target) + (event.key === 'ArrowDown' ? 1 : -1)]?.click();
  };
  document.getElementById('projectsBtn').onclick = () => {window.NRCViewManager.setActiveView('projects'); load(null);};
  function openTask(row, unread=false) {
    window.NRCViewManager.setActiveView('projects');
    function locate(cursor='') {
      request({op:'list',cursor},result=>{
        const match = result.projects?.find(p => p.id === row.project_id);
        if (!match) {if(result.cursor) locate(result.cursor); else notice.textContent='PROJECT NOT FOUND'; return;}
        listPage=result; listCursor=cursor;
        request({op:'task_get',project_id:row.project_id,task_id:row.id},detail=>{
          tab='Tasks';
          load(match,'',false,()=>editor('task',detail.tasks[0],undefined,unread ? seen(match.id,row.id) : ''));
        });
      });
    }
    locate();
  }
  window.NRCCustomerProjects = {work,seen,openTask,handleError:(id,message) => settle(id,null,message), handlePage(view) {
    const id=view.getUint32(2);
    try {settle(id, JSON.parse(new TextDecoder().decode(new Uint8Array(view.buffer,view.byteOffset+6,view.byteLength-6))));}
    catch {settle(id,null,'INVALID PROJECT RESPONSE');}
  }};
})();
