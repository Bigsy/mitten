// A self-contained Parcel session. All requests, edits and replays stay in this page.
const api = 'api.parcel.test';
const local = 'localhost:8787';
const web = 'shop.parcel.test';
const reasons = { 101: 'Switching Protocols', 200: 'OK', 201: 'Created', 204: 'No Content', 422: 'Unprocessable Content' };
const encoder = new TextEncoder();
const wireBody = body => typeof body === 'string' ? body : JSON.stringify(body) ?? '';
const byteCount = body => encoder.encode(wireBody(body)).length;

function exchange(app, method, host, path, status, time, options = {}) {
  const { request, response, requestType = 'application/json', responseType = 'application/json' } = options;
  const protocol = options.protocol ?? (host === local ? 'HTTP' : 'HTTPS');
  const requestHeaders = { Host: host, Accept: response ? responseType : '*/*' };
  const responseHeaders = { ...options.headers };
  if (request) requestHeaders['Content-Type'] = requestType;
  if (response) responseHeaders['Content-Type'] = responseType;
  if (protocol === 'WebSocket') {
    Object.assign(requestHeaders, { Connection: 'Upgrade', Upgrade: 'websocket' });
    Object.assign(responseHeaders, { Connection: 'Upgrade', Upgrade: 'websocket' });
  }
  return { app, method, host, path, protocol, status, statusReason: reasons[status], time,
    request, response, requestHeaders, responseHeaders, system: app === 'System',
    size: byteCount(request) + byteCount(response) };
}

function placeOrder(quantity, retry = false) {
  const ok = quantity > 0;
  return exchange('Parcel', 'POST', api, '/v1/orders', ok ? 201 : 422, retry ? 23 : 18, {
    request: { quantity },
    response: ok ? { order: 18, state: 'shipped' } : { error: 'quantity must be positive' },
    headers: ok ? { Location: '/v1/orders/18' } : { 'X-Parcel-Validation': 'quantity' }
  });
}

const order = placeOrder(0);
const sample = [
  exchange('Parcel', 'GET', api, '/v1/projects', 200, 42, { response: { id: 42, name: 'Parcel' } }),
  exchange('Terminal', 'GET', local, '/health', 200, 3, { response: { service: 'warehouse', status: 'ok' } }),
  order,
  exchange('Safari', 'GET', web, '/orders/130', 200, 29, {
    responseType: 'text/html', response: '<h1>Order 130</h1>\n<p>Out for delivery</p>'
  }),
  exchange('Parcel', 'PATCH', api, '/v1/projects/42', 200, 62, {
    request: { name: 'Parcel Express' }, response: { id: 42, name: 'Parcel Express' }
  }),
  exchange('Terminal', 'DELETE', local, '/v1/session', 204, 14),
  exchange('Parcel', 'POST', api, '/v1/shipments/130/labels', 201, 104, {
    request: { format: 'pdf' }, response: { label: 'label-130.pdf' }
  }),
  exchange('Safari', 'GET', web, '/assets/checkout.js', 200, 24, {
    responseType: 'text/javascript', response: 'const currency = "GBP";\nconst deliveryDays = 2;'
  }),
  exchange('Safari', 'GET', web, '/assets/parcel.css', 200, 9, {
    responseType: 'text/css', response: '.shipped {\n  color: #318655;\n}'
  }),
  exchange('Safari', 'GET', web, '/assets/label.svg', 200, 13, {
    responseType: 'image/svg+xml', response: '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="48"><rect width="100" height="48" rx="6" fill="#ffa349"/><text x="12" y="30" font-family="monospace" font-size="18">P130-UK</text></svg>'
  }),
  exchange('Safari', 'POST', web, '/checkout', 200, 87, {
    requestType: 'application/x-www-form-urlencoded', request: 'item=label&quantity=2', response: { total: 12 }
  }),
  exchange('Parcel', 'POST', api, '/graphql', 200, 56, {
    requestType: 'application/graphql', request: '{ shipment(id: 130) { state } }',
    response: { data: { shipment: { state: 'shipped' } } }
  }),
  exchange('Terminal', 'GET', local, '/manifest.xml', 200, 6, {
    responseType: 'application/xml', response: '<manifest>\n  <order id="130"/>\n</manifest>'
  }),
  exchange('Safari', 'GET', api, '/v1/updates', 101, 28, { protocol: 'WebSocket' }),
  exchange('System', 'GET', 'time.example.test', '/sync', 200, 32, {
    responseType: 'text/plain', response: 'Clock synchronised'
  })
];

const byId = id => document.getElementById(id);
const demo = byId('demo');
const sidebar = byId('sidebar');
const search = byId('query');
const inspector = byId('inspector');
const rows = byId('rows');
const tip = byId('tip');
const compact = matchMedia('(max-width: 760px)');
const notes = new Map();
const presetExamples = [
  { name: 'Failed orders', query: 'app:Parcel status:4xx' },
  { name: 'JSON over HTTPS', query: 'protocol:https type:json' },
  { name: 'Local requests', query: 'host:localhost' }
];
let flows, scope, selected, replay, saved, query, sortKey, ascending;
let preferred, comparing;
let tabs = ['Body', 'Body'];

function icon(name) {
  return `<svg aria-hidden="true"><use href="#${name}"/></svg>`;
}

function escapeHTML(value) {
  return String(value).replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');
}

function button(label, action, title) {
  const el = document.createElement('button');
  el.type = 'button';
  el.textContent = label;
  el.onclick = action;
  if (title) el.title = title;
  return el;
}

function appIcon(name) {
  const marks = { Parcel: 'P', Terminal: '>_', Safari: '', System: '⚙' };
  return `<span class="app ${name.toLowerCase()}"><b aria-hidden="true">${marks[name]}</b>${name}</span>`;
}

function inScope(flow, value = scope) {
  return !value || flow.app === value || flow.host === value;
}

function setSidebar(open) {
  sidebar.hidden = !open;
  byId('toggle').setAttribute('aria-expanded', open);
}

function drawScopes() {
  const scopes = byId('scopes');
  scopes.replaceChildren();
  byId('all-scope').replaceChildren();
  function addScope(value, label) {
    const item = button('', () => {
      scope = value;
      if (compact.matches) {
        setSidebar(false);
        byId('toggle').focus({ preventScroll: true });
      }
      render();
    });
    item.dataset.value = value;
    const count = flows.filter(flow => inScope(flow, value)).length;
    item.innerHTML = label + `<span class="total">${count}</span>`;
    (value ? scopes : byId('all-scope')).append(item);
  }
  addScope('', icon('activity') + 'All Traffic');
  for (const [field, title] of [['app', 'Apps'], ['host', 'Domains']]) {
    const heading = document.createElement('p');
    heading.textContent = title;
    scopes.append(heading);
    const names = new Set(flows.map(flow => flow[field]));
    for (const name of names) {
      addScope(name, field === 'app' ? appIcon(name) : `<i class="${name === local ? 'local' : ''}"></i>${name}`);
    }
  }
}

function setQuery(value) {
  search.value = value;
  render();
}

function clearFilters() {
  scope = '';
  setQuery('');
  search.focus({ preventScroll: true });
}

function applyPreset(value) {
  closePopover();
  if (compact.matches) setSidebar(false);
  setQuery(value);
  search.focus({ preventScroll: true });
}

function revealOrder(filter) {
  scope = '';
  preferred = order;
  selected = undefined;
  setQuery(filter);
  demo.focus({ preventScroll: true });
}

const protocolButtons = [null, ...trafficFilters.protocols].map(protocol => {
  const item = button(protocol || 'All', () => setQuery(query.withQuick({ protocol })),
    protocol ? `Show ${protocol} requests` : 'Clear the protocol filter and keep the other filters');
  byId('protocols').append(item);
  return item;
});

const typeButtons = trafficFilters.types.map(type => {
  const item = button(type, () => setQuery(query.withQuick({ type: query.type === type ? null : type })));
  byId('types').append(item);
  return item;
});

// Shorter bars keep the least common types in a native picker.
const more = document.createElement('label');
more.className = 'more';
more.innerHTML = `<span></span>${icon('chevron')}<select aria-label="More content types"></select>`;
byId('types').append(more);
const picker = more.querySelector('select');
picker.onchange = () => setQuery(query.withQuick({ type: picker.value || null }));
const systemButton = byId('hide-system');
systemButton.onclick = () => setQuery(query.withQuick({ hideSystem: !query.hideSystem }));

function updateQuickFilters() {
  const width = byId('types').clientWidth;
  const visible = width >= 463 ? typeButtons.length : width >= 358 ? 6 : width >= 248 ? 4 : width >= 170 ? 2 : 1;
  protocolButtons.forEach((item, i) => item.setAttribute('aria-pressed', query.protocol === (trafficFilters.protocols[i - 1] || null)));
  typeButtons.forEach((item, i) => {
    item.hidden = i >= visible;
    item.setAttribute('aria-pressed', query.type === item.textContent);
  });
  systemButton.setAttribute('aria-pressed', query.hideSystem);
  more.hidden = visible === typeButtons.length;
  const extra = trafficFilters.types.slice(visible);
  const active = extra.includes(query.type);
  more.classList.toggle('active', active);
  more.firstElementChild.textContent = active ? query.type : 'More';
  picker.replaceChildren(new Option(active ? 'Clear type' : 'More', ''), ...extra.map(t => new Option(t, t)));
  picker.options[0].disabled = !active;
  picker.value = active ? query.type : '';
}

function drawSaved() {
  const shortcuts = byId('shortcuts');
  const presets = byId('presets');
  shortcuts.replaceChildren();
  presets.replaceChildren();
  for (const preset of saved) {
    const apply = () => applyPreset(preset.query);
    const shortcut = button('', apply, preset.query);
    shortcut.innerHTML = icon('bookmark');
    shortcut.append(preset.name);
    shortcut.dataset.query = preset.query;
    shortcuts.append(shortcut);
    const entry = document.createElement('div');
    const item = button(preset.name, apply);
    const code = document.createElement('code');
    code.textContent = preset.query;
    item.append(code);
    const remove = button('', () => {
      saved = saved.filter(other => other !== preset);
      drawSaved();
      byId('dismiss').focus({ preventScroll: true });
    }, 'Remove filter');
    remove.setAttribute('aria-label', 'Remove ' + preset.name);
    remove.innerHTML = icon('trash');
    entry.append(item, remove);
    presets.append(entry);
  }
  if (!saved.length) {
    presets.textContent = 'No saved filters';
    shortcuts.append(button('Save a filter…', () => {
      if (compact.matches) setSidebar(false);
      openPopover('saved');
    }));
  }
  highlightSaved();
}

function highlightSaved() {
  for (const item of byId('shortcuts').querySelectorAll('[data-query]')) {
    item.setAttribute('aria-pressed', item.dataset.query === search.value.trim());
  }
}

const popover = byId('popover');
let popoverTrigger;

function closePopover() {
  popover.hidden = true;
  popoverTrigger?.setAttribute('aria-expanded', 'false');
  popoverTrigger = undefined;
}

function openPopover(id) {
  closePopover();
  if (compact.matches) setSidebar(false);
  const help = id === 'syntax';
  byId('pop-title').textContent = help ? 'Traffic filter syntax' : 'Saved Filters';
  byId('examples').hidden = !help;
  byId('library').hidden = help;
  byId('save-form').hidden = true;
  byId('save-current').disabled = query.isEmpty;
  popoverTrigger = byId(id);
  popoverTrigger.setAttribute('aria-expanded', 'true');
  popover.hidden = false;
  const firstAction = popover.querySelector('#examples:not([hidden]) button, #library:not([hidden]) button:enabled');
  (firstAction || byId('dismiss')).focus({ preventScroll: true });
}

function dismiss() {
  closePopover();
  search.focus({ preventScroll: true });
}

for (const id of ['saved', 'syntax']) {
  byId(id).onclick = () => popoverTrigger === byId(id) ? dismiss() : openPopover(id);
}
byId('dismiss').onclick = dismiss;
byId('save-current').onclick = () => {
  byId('pop-title').textContent = 'Save Current Filter';
  byId('save-query').textContent = search.value;
  byId('library').hidden = true;
  byId('save-form').hidden = false;
  byId('filter-name').value = '';
  byId('filter-name').setCustomValidity('');
  byId('filter-name').focus({ preventScroll: true });
};
byId('cancel-save').onclick = () => {
  openPopover('saved');
  byId('save-current').focus({ preventScroll: true });
};
byId('filter-name').oninput = e => e.target.setCustomValidity('');
byId('save-form').onsubmit = event => {
  event.preventDefault();
  const input = byId('filter-name');
  const name = input.value.trim();
  const duplicate = saved.some(item => item.name.toLowerCase() === name.toLowerCase());
  if (!name || duplicate) {
    input.setCustomValidity(duplicate ? 'A saved filter already has this name.' : 'Enter a filter name.');
    input.reportValidity();
    return;
  }
  saved.push({ name, query: byId('save-query').textContent });
  saved.sort((a, b) => a.name.localeCompare(b.name));
  drawSaved();
  byId('cancel-save').click();
};

for (const example of ['app:Parcel status:4xx', 'method:POST host:api.parcel.test',
  'protocol:https type:json', 'header:x-parcel-validation', 'body:"quantity must be positive"']) {
  byId('examples').append(button(example, () => applyPreset(example)));
}

const headings = [
  ['index', '#'], ['method', 'Method'], ['url', 'URL'], ['app', 'App'],
  ['status', 'Status'], ['time', 'Time'], ['size', 'Size']
];
const sortButtons = headings.map(([field, label]) => {
  const item = button(label, () => {
    ascending = sortKey !== field || !ascending;
    sortKey = field;
    render();
  });
  document.querySelector('.columns').append(item);
  return item;
});

function sortedVisible() {
  const visible = flows.filter(flow => inScope(flow) && query.matches(flow));
  function value(flow) {
    if (sortKey === 'index') return flows.indexOf(flow);
    if (sortKey === 'url') return flow.host + flow.path;
    return flow[sortKey];
  }
  return visible.sort((a, b) => {
    const x = value(a), y = value(b);
    return (ascending ? 1 : -1) * (typeof x === 'string' ? x.localeCompare(y) : x - y);
  });
}

function badge(flow) {
  return `<span class="code ${flow.status >= 400 ? 'error' : ''}" title="${flow.statusReason}">${flow.status}</span>`;
}

function rowButton(flow) {
  const index = flows.indexOf(flow);
  const row = button('', () => {
    preferred = flow;
    if (flow !== selected) selectFlow(flow);
  });
  row.className = 'row';
  row.dataset.index = index;
  const url = flow.host + flow.path;
  const label = flow.replay ? 'Replay ' : '';
  row.setAttribute('aria-label', `${label}${flow.method} ${url}, ${flow.app}, status ${flow.status}, ${flow.time} ms${notes.has(flow) ? ', has note' : ''}`);
  const scheme = flow.protocol === 'WebSocket' ? 'wss' : flow.protocol.toLowerCase();
  row.title = `${scheme}://${url}`;
  row.innerHTML = `
    <span class="index">${index + 1}</span>
    <span class="method ${flow.method}">${flow.method}</span>
    <span class="url">${flow.replay ? icon('replay-icon') : ''}${notes.has(flow) ? icon('note-icon') : ''}<span class="${flow.host === local ? 'local' : 'host'}">${flow.host}</span>${flow.path}</span>
    ${appIcon(flow.app)} ${badge(flow)} <span class="duration">${flow.time} ms</span><span class="size">${flow.size} B</span>`;
  return row;
}

function selectFlow(flow) {
  if (flow !== selected) {
    comparing = Boolean(flow?.replay);
    tabs = [(flow?.request || comparing) ? 'Body' : 'Headers', flow?.response ? 'Body' : 'Headers'];
    selected = flow;
    showDetails();
  }
  for (const row of rows.querySelectorAll('.row')) {
    row.setAttribute('aria-pressed', flows[row.dataset.index] === flow);
  }
}

function render() {
  query = trafficFilters.parse(search.value);
  updateQuickFilters();
  highlightSaved();
  byId('clear').hidden = !search.value;
  for (const item of sidebar.querySelectorAll('[data-value]')) {
    item.setAttribute('aria-pressed', item.dataset.value === scope);
  }
  byId('toggle').classList.toggle('active', Boolean(scope));
  const visible = sortedVisible();
  const count = visible.length === flows.length ? flows.length : `${visible.length} of ${flows.length}`;
  byId('count').textContent = `${scope ? scope + ' · ' : ''}${count} requests`;
  sortButtons.forEach((item, i) => {
    const [field, label] = headings[i];
    const active = field === sortKey;
    item.title = 'Sort by ' + (field === 'index' ? 'arrival' : label) + (active && ascending ? ' descending' : ' ascending');
    item.setAttribute('aria-label', item.title);
    item.dataset.sort = active ? (ascending ? 'up' : 'down') : '';
  });
  rows.replaceChildren(...visible.map(rowButton));
  if (!visible.length) {
    const empty = document.createElement('div');
    empty.className = 'empty';
    empty.textContent = 'No matching requests.';
    empty.append(button('Clear filters', clearFilters));
    rows.append(empty);
  }
  selectFlow(visible.includes(preferred) ? preferred : visible.includes(selected) ? selected : visible[0]);
  const current = rows.querySelector('[aria-pressed=true]');
  if (!current) rows.scrollTop = 0;
  else if (current.offsetTop < rows.scrollTop) rows.scrollTop = current.offsetTop;
  else if (current.offsetTop + current.offsetHeight > rows.scrollTop + rows.clientHeight) {
    rows.scrollTop = current.offsetTop + current.offsetHeight - rows.clientHeight;
  }
}

function formatBody(data) {
  if (data == null) return 'No body';
  if (typeof data === 'string') return escapeHTML(data);
  return JSON.stringify(data, null, 2).replace(/"[^"]*"|-?\d+/g, (part, index, json) => {
    const style = json[index + part.length] === ':' ? 'key' : part.startsWith('"') ? 'string' : 'number';
    return `<span class="${style}">${escapeHTML(part)}</span>`;
  });
}

function formatHex(data) {
  const bytes = encoder.encode(wireBody(data));
  const lines = [];
  for (let i = 0; i < bytes.length; i += 8) {
    const offset = i.toString(16).padStart(4, '0');
    const chunk = [...bytes.slice(i, i + 8)];
    const hex = chunk.map(byte => byte.toString(16).padStart(2, '0')).join(' ');
    lines.push(`<span class="key">${offset}</span>  ${hex}`);
  }
  return lines.join('\n') || 'No body';
}

function message(flow, side, tab) {
  const data = flow[side];
  if (tab === 'Headers') {
    const headers = flow[side + 'Headers'];
    const list = Object.entries(headers).map(([key, value]) =>
      `<span class="key">${escapeHTML(key)}</span>: ${escapeHTML(value)}`);
    return list.join('\n') || 'No headers';
  }
  if (tab === 'Hex') return formatHex(data);
  if (tab === 'Raw') return escapeHTML(wireBody(data)) || 'No body';
  if (flow.responseHeaders['Content-Type'] === 'image/svg+xml' && side === 'response') {
    return `<img alt="Parcel label P130-UK" src="data:image/svg+xml,${encodeURIComponent(data)}">`;
  }
  return formatBody(data);
}

function pane(flow, side, title, index) {
  return `<section class="pane" aria-label="${title}">
    <div class="pane-head"><strong>${title}</strong>${comparing ? badge(flow) : ''}
      <div class="tabs" role="group" aria-label="${title} view">
        ${['Headers', 'Body', 'Raw', 'Hex'].map(tab =>
          `<button data-pane="${index}" aria-pressed="${tab === tabs[index]}">${tab}</button>`).join('')}
      </div>
    </div>
    <pre tabindex="0">${message(flow, side, tabs[index])}</pre>
  </section>`;
}

function showDetails() {
  if (!selected) {
    inspector.innerHTML = '<div class="empty">No request selected</div>';
    tip.textContent = 'Clear filters to see every request again. Your notes and saved filters will stay here.';
    return;
  }
  const canEdit = selected === order || selected === replay;
  const note = notes.get(selected);
  const scheme = selected.protocol === 'WebSocket' ? 'wss' : selected.protocol.toLowerCase();
  inspector.innerHTML = `
    <div class="summary">
      <div class="source"><span class="method ${selected.method}">${selected.method}</span>
        <span class="address">${scheme}://${selected.host}${selected.path}</span>
        <span class="source-app">${selected.app}</span>${badge(selected)}
      </div>
      <div class="actions-row">
        ${canEdit ? `<button id="edit">${icon('replay-icon')}${selected.replay ? 'Edit again' : 'Edit &amp; Resend'}</button>` : ''}
        ${selected.replay ? `<button id="compare">${comparing ? 'Show request' : 'Compare with Original'}</button>` : ''}
        <button id="note">${icon('note-icon')}${note ? 'Edit Note' : 'Add Note'}</button>
      </div>
      ${note ? `<p class="annotation">${escapeHTML(note)}</p>` : ''}
    </div>
    ${comparing ? pane(order, 'response', 'Original', 0) : pane(selected, 'request', 'Request', 0)}
    ${pane(selected, 'response', comparing ? 'Replay' : 'Response', 1)}`;
  if (canEdit) byId('edit').onclick = editOrder;
  if (selected.replay) byId('compare').onclick = () => {
    comparing = !comparing;
    showDetails();
    byId('compare').focus({ preventScroll: true });
  };
  byId('note').onclick = editNote;
  for (const item of inspector.querySelectorAll('[data-pane]')) {
    item.onclick = () => {
      tabs[item.dataset.pane] = item.textContent;
      const side = comparing || item.dataset.pane === '1' ? 'response' : 'request';
      const flow = comparing && item.dataset.pane === '0' ? order : selected;
      const pre = item.closest('.pane').querySelector('pre');
      pre.innerHTML = message(flow, side, item.textContent);
      pre.scrollTop = 0;
      for (const tab of item.parentElement.children) tab.setAttribute('aria-pressed', tab === item);
    };
  }
  if (selected.replay) {
    tip.textContent = selected.status === 201
      ? `Changing quantity from 0 to ${selected.request.quantity} turned a 422 into a 201. Compare the response headers too.`
      : 'Still a 422. Try again with a quantity of 1 or more.';
  } else if (selected === order) {
    tip.textContent = 'Choose Edit & Resend, change the quantity to 1 and see what comes back.';
  } else {
    tip.textContent = 'Choose All Traffic and filter by status:4xx to find the failed order.';
  }
}

function editNote() {
  const form = document.createElement('form');
  form.className = 'note-editor actions-row';
  form.innerHTML = `<input aria-label="Request note" maxlength="160" placeholder="Add a note to this request">
    <button type="button">Cancel</button><button class="primary">Save</button>`;
  inspector.querySelector('.actions-row').replaceWith(form);
  inspector.querySelector('.annotation')?.remove();
  const input = form.querySelector('input');
  input.value = notes.get(selected) || '';
  const finish = () => {
    showDetails();
    byId('note').focus({ preventScroll: true });
  };
  form.querySelector('button').onclick = finish;
  form.onsubmit = event => {
    event.preventDefault();
    if (input.value.trim()) notes.set(selected, input.value.trim());
    else notes.delete(selected);
    render();
    finish();
  };
  input.focus({ preventScroll: true });
}

function editOrder() {
  const wasComparing = comparing;
  inspector.querySelector('.actions-row').remove();
  inspector.querySelector('.pane').outerHTML = `
    <form class="pane order-form">
      <div class="pane-head"><strong>Request</strong><button type="button">Cancel</button><button class="primary">Resend</button></div>
      <pre>{
  <label for="quantity" class="key">"quantity"</label>: <input id="quantity" type="number" required min="-9999" max="9999" value="${selected.request.quantity}">
}</pre>
    </form>`;
  comparing = false;
  inspector.querySelector('.pane + .pane strong').textContent = 'Response';
  inspector.querySelector('.pane + .pane .code')?.remove();
  tip.textContent = 'Enter a positive quantity and choose Resend. This demo stays in your browser.';
  const input = byId('quantity');
  input.focus({ preventScroll: true });
  input.select();
  inspector.querySelector('button[type=button]').onclick = () => {
    comparing = wasComparing;
    showDetails();
    byId('edit').focus({ preventScroll: true });
  };
  inspector.querySelector('form').onsubmit = event => {
    event.preventDefault();
    resend(input.valueAsNumber);
  };
}

function resend(quantity) {
  notes.delete(replay);
  replay = placeOrder(quantity, true);
  replay.replay = true;
  flows = [...sample];
  flows.splice(sample.indexOf(order) + 1, 0, replay);
  preferred = replay;
  drawScopes();
  // Reveal the result when a status or response filter would hide it.
  setQuery(query.matches(replay) ? search.value : query.hideSystem ? 'system:hide' : '');
  byId('edit').focus({ preventScroll: true });
}

function reset() {
  closePopover();
  setSidebar(!compact.matches);
  scope = '';
  search.value = '';
  replay = undefined;
  flows = [...sample];
  saved = [...presetExamples];
  notes.clear();
  selected = undefined;
  preferred = order;
  sortKey = 'index';
  ascending = true;
  drawScopes();
  drawSaved();
  render();
}

search.oninput = () => { closePopover(); render(); };
byId('clear').onclick = () => { dismiss(); setQuery(''); };
byId('toggle').onclick = () => {
  closePopover();
  setSidebar(sidebar.hidden);
  if (compact.matches && !sidebar.hidden) sidebar.querySelector('button').focus({ preventScroll: true });
};
byId('reset').onclick = reset;
byId('try-filter').onclick = () => revealOrder('method:POST status:4xx');
document.querySelector('.try-demo').onclick = () => revealOrder('');
compact.addEventListener('change', () => setSidebar(!compact.matches));
new ResizeObserver(updateQuickFilters).observe(byId('types'));

function closeOutside(target) {
  if (!popover.hidden && !popover.contains(target) && target !== popoverTrigger && !popoverTrigger.contains(target)) closePopover();
  if (compact.matches && !sidebar.contains(target) && !byId('toggle').contains(target)) setSidebar(false);
}
document.addEventListener('pointerdown', event => closeOutside(event.target));
// WebKit focuses the enclosing section during a click on a popover button.
// Pointer dismissal already checks the actual target before that happens.
document.addEventListener('focusin', event => {
  if (event.target !== demo) closeOutside(event.target);
});
demo.addEventListener('keydown', event => {
  if (event.key !== 'Escape') return;
  if (!popover.hidden) {
    if (!byId('save-form').hidden) byId('cancel-save').click();
    else dismiss();
  } else if (compact.matches && !sidebar.hidden) {
    setSidebar(false);
    byId('toggle').focus();
  } else if (event.target === search) {
    setQuery('');
  } else if (event.target.closest('form')) {
    event.target.closest('form').querySelector('button[type=button]').click();
  } else return;
  event.preventDefault();
});
reset();
