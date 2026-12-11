import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
import frames from './protocol-js/frames.js';
import NRCWorkspaceRequests from './protocol-js/workspace-requests.js';

class Element extends EventTarget {
  children = [];
  dataset = {};
  style = {setProperty() {}};
  offsetWidth = 200;
  isConnected = true;
  focus() { this.focused = true; }
  click() { this.onclick(); }
  after(item) {this.following=item;}
  add(item) {this.append(item);}
  append(...items) { this.children.push(...items); }
  replaceChildren(...items) { this.children = items; }
  setAttribute(name, value) { this[name] = value; }
  child() { const el = new Element(); this.append(el); return el; }
  createTHead() { return this.child(); }
  createTBody() { return this.child(); }
  insertRow() { return this.child(); }
  insertCell() { return this.child(); }
  find(label) { return this.textContent === label || this['aria-label'] === label ? this : this.children.map(child => child.find(label)).find(Boolean); }
  querySelectorAll() {return this.children.filter(child => child.dataset.projectId);}
  querySelector(selector) {return selector.includes('nav-tab') ? this.find('People & Access') : selector==='header' ? this.children[0] : undefined;}
}

test('project selection, status totals, filtered task paging and direct versus inherited links', async () => {
  const elements = Object.fromEntries(['projectsPanel','projectsBtn','projectControls','projectRegister','projectRows','projectInspector','projectsStatus'].map(id => [id,new Element()]));
  let opened;
  const window = {NRCViewManager:{setActiveView() {}}, NRCTickets:{statusLabels:{open:'OPEN'},open:(company,id)=>opened=id}, NRCReviews:{open:id=>opened=id},NRCDialog:{prompt:async()=>'Delivery',confirm:async()=>true}};
  const fields = new Map();
  window.NRCFrames = frames;
  window.NRCWorkspaceRequests = NRCWorkspaceRequests;
  let picker;
  window.NRCLinksUI={openEntityPicker:options=>picker=options};
  window.NRCReviews.request=async(op,{run_id})=>({run:{id:run_id,form_id:'71'}});
  window.NRCInspector={openEntity:ref=>opened=[ref.id,ref.runId]};
  window.NRCDetailUI = {inlineField:spec => {fields.set(spec.key,spec); return spec.display;}};
  let request, id = 0;
  const links = [];
  vm.runInNewContext(readFileSync(new URL('./customer-projects.js',import.meta.url),'utf8'), {
    window, document:{getElementById:id=>elements[id], createElement:()=>new Element()}, ws:{readyState:1}, WebSocket:{OPEN:1}, serverReady:true,
    TextEncoder, TextDecoder, setTimeout, clearTimeout, Option:class extends Element {}, Opcode:{C_CustomerProject:1}, getRpcCorrelationId:()=>++id,
    sendPacket:frame=>{
      request=JSON.parse(new TextDecoder().decode(new Uint8Array(frame,2,frame.byteLength-6)));
      if(request.op === 'project_links') {
        const {kind,cursor} = request, rpc=id;
        links.push(request);
        queueMicrotask(()=>reply({links:[{id:kind==='ticket'?'11':'23',kind,title:kind+' record',status:'open',direct:kind==='review',task_count:2}],cursor:cursor?'':'more'},rpc));
      }
    },
  });
  const reply = (fields,rpc=id) => {
    const data = new TextEncoder().encode(JSON.stringify({status:'ok',...fields}));
    const view = new DataView(new ArrayBuffer(data.length+6)); view.setUint16(0,185); view.setUint32(2,rpc); new Uint8Array(view.buffer,6).set(data);
    window.NRCCustomerProjects.handlePage(view);
  };
  const {projectRows:master, projectInspector:record} = elements;
  const pilot={id:'7',title:'Pilot',company_id:'4',open_count:20,active_count:6,done_count:4};
  elements.projectsBtn.onclick(); reply({projects:[{...pilot,id:'6',title:'Other'},pilot]});
  assert.ok(record.hidden); assert.ok(master.find('30 TASKS'));
  master.onkeydown({key:'ArrowDown',target:master.find('Other'),preventDefault() {}});
  reply({projects:[pilot]});
  reply({tasks:[{id:'8',revision:'1',title:'Routine',status:0,assignee:'nrc:3'}],cursor:'1'});
  assert.deepEqual(request,{op:'groups',project_id:'7',cursor:''}); reply({groups:[]});
  reply({people:[{key:'nrc:3',name:'Ada'}]});
  const owner = fields.get('project-task-assignee-8');
  assert.equal(owner.display,'Ada');
  assert.deepEqual(Array.from(owner.options(),person=>person.value),['','nrc:3']);
  assert.equal(record.find('▾ UNGROUPED'),undefined);
  assert.equal(master.find('Pilot').focused,true);
  assert.equal(master.find('Pilot')['aria-pressed'],'true');
  assert.equal(record.find('BOARD'),undefined);
  record.find('URGENT ONLY').onclick();
  assert.deepEqual(request,{op:'tasks',project_id:'7',cursor:'',urgent_only:true});
  reply({tasks:[{id:'9',revision:'1',title:'Urgent open',status:0,urgent:true}],cursor:'43'});
  reply({groups:[]}); reply({people:[]});
  assert.equal(record.find('Routine'),undefined);
  record.find('NEXT PAGE').onclick();
  assert.deepEqual(request,{op:'tasks',project_id:'7',cursor:'43',urgent_only:true});
  reply({tasks:[{id:'10',revision:'1',title:'Signed off',status:2,urgent:true,group_id:'3'},{id:'11',revision:'1',title:'New ungrouped task',status:0,urgent:true}]});
  reply({groups:[{id:'3',title:'Intake',open_count:10,active_count:2,done_count:1}],cursor:'3'});
  assert.equal(request.cursor,'3'); reply({groups:[{id:'4',title:'Release',open_count:10,active_count:4,done_count:3}]});
  reply({people:[]}); assert.ok(record.find('1 / 13 DONE')); assert.ok(record.find('New ungrouped task')); assert.ok(record.find('▾ UNGROUPED'));
  record.find('+ TASK IN Intake').click(); reply({people:[]});
  const form=record.children[0].following;
  const select=form.children.flatMap(field=>field.children).find(input=>input.name==='group_id');
  assert.equal(select.value,'3');
  assert.equal(select.children.length,3);
  assert.ok(record.find('Signed off')); assert.ok(record.find('DONE'));
  assert.ok(record.find('OPEN 20 · IN PROGRESS 6 · DONE 4'));
  await new Promise(setImmediate);
  const tickets=record.find('TICKETS'), reviews=record.find('REVIEWS');
  assert.equal(tickets.find('REMOVE DIRECT LINK'),undefined);
  assert.ok(tickets.find('OPEN')); assert.ok(tickets.find('#11')); assert.ok(tickets.find('2 TASKS')); assert.ok(reviews.find('DIRECT · 2 TASKS'));
  tickets.find('ticket record').click(); assert.equal(opened,'11');
  reviews.find('review record').click(); await new Promise(setImmediate); assert.deepEqual(opened,[71n,'23']);
  tickets.find('NEXT TICKETS').click(); assert.deepEqual(links.at(-1),{project_id:'7',kind:'ticket',op:'project_links',cursor:'more'});
  reviews.find('REMOVE DIRECT LINK').click(); assert.deepEqual(request,{project_id:'7',kind:'review',op:'project_unlink',target_id:'23'}); reply({});
  tickets.find('LINK TICKET').click(); const save=picker.onSelect({id:19n}); assert.deepEqual(request,{project_id:'7',kind:'ticket',op:'project_link',target_id:'19'}); reply({}); await save;
  record.find('Actions for Intake').click();
  for (const [label,op,group_id,title] of [['+ GROUP','group_create','0','Delivery'],['RENAME','group_rename','3','Delivery'],['DISSOLVE','group_delete','3','']]) {
    record.find(label).click(); await new Promise(setImmediate);
    assert.deepEqual(request,{op,project_id:'7',group_id,title}); reply({status:'refused'});
  }
  record.find('People & Access').click(); reply({people:[{key:'nrc:3',name:'Ada'},{key:'portal:2000000000000001',name:'Ada'}]});
  assert.ok(record.find('Ada · STAFF')); assert.ok(record.find('ADD STAFF')); assert.ok(record.find('GRANT ACCESS'));
  record.find('Ada · PORTAL #2305843009213693953').find('REVOKE ACCESS').click(); await new Promise(setImmediate);
  assert.deepEqual(request,{op:'revoke',project_id:'7',account_id:'2305843009213693953'}); reply({status:'refused'});
  record.find('Return to project list').click(); reply({projects:[pilot]});
  assert.equal(master.find('Pilot').focused,true); assert.ok(record.hidden);
  elements.projectsBtn.click(); reply({projects:[{id:'7',title:'Legacy project'}]});
  assert.equal(elements.projectsStatus.textContent,'SERVER UPDATE REQUIRED FOR PROJECT DETAILS');
  elements.projectsBtn.click(); reply({tasks:[{id:'8',revision:'1',status:3}]});
  assert.equal(elements.projectsStatus.textContent,'INVALID PROJECT RESPONSE');
  assert.equal(elements.projectsPanel.inert,false);
});
