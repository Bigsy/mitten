const assert = require('node:assert/strict');
const test = require('node:test');
const { parse, protocols, types } = require('../website/filters.js');

const order = {
  app: 'Parcel Helper', method: 'POST', host: 'api.parcel.test:8443', path: '/v1/orders',
  status: 422, statusReason: 'Unprocessable Content', protocol: 'HTTPS', system: false,
  requestHeaders: { 'Content-Type': 'application/json', 'X-Request-ID': 'DEMO-order' },
  responseHeaders: { 'X-Cache': 'MISS' }, request: { quantity: 0 },
  response: 'quantity must be positive'
};

test('only effective queries can be saved', () => {
  for (const query of ['', '  ', '""', 'app: status: body: type: system:']) {
    assert.equal(parse(query).isEmpty, true, query);
  }
  for (const query of ['status:4xx', 'protocol:http', 'type:css', 'system:hide', 'orders']) {
    assert.equal(parse(query).isEmpty, false, query);
  }
});

test('quick clauses take the last valid value and preserve the rest of the query', () => {
  const query = parse('protocol:http  APP:"Parcel Helper" type:css protocol:HTTPS type:json system:hide protocol:ftp');
  assert.equal(query.protocol, 'HTTPS');
  assert.equal(query.type, 'JSON');
  assert.equal(query.hideSystem, true);
  assert.equal(query.withQuick({ protocol: 'WebSocket', hideSystem: false }),
    'protocol:websocket type:json  APP:"Parcel Helper" protocol:ftp');
  assert.equal(query.withQuick({ protocol: null, type: null, hideSystem: false }),
    ' APP:"Parcel Helper" protocol:ftp');
  assert.equal(parse('app:Parcel  protocol:https').withQuick({ protocol: null }), 'app:Parcel ');
});

test('quick changes keep quoted literals and unfinished quotes intact', () => {
  const query = parse('"type:json" app:"Parcel Hel');
  const flow = { ...order, path: '/lookup?search=type:json' };
  assert.equal(query.type, null);
  assert.equal(query.matches(flow), true);
  assert.equal(query.withQuick({ type: 'JSON' }), 'type:json "type:json" app:"Parcel Hel');
  assert.equal(parse('protocol:"https"').protocol, 'HTTPS');
  assert.equal(parse('type:playlist').matches(order), false);
  assert.equal(parse('system:other').matches({ ...flow, path: '/system:other' }), true);
  assert.equal(parse('status: protocol: type: app: header:').matches(order), true);
});

test('metadata searches combine text, partial apps and hosts, exact methods, and status codes', () => {
  assert.equal(parse('app:parcel host:parcel.test method:post status:4XX https://api.parcel.test:8443/v1').matches(order), true);
  assert.equal(parse('status:422 "422 unprocessable" failed').matches(order), true);
  assert.equal(parse('host:8443').matches(order), false);
  assert.equal(parse('host:orders').matches(order), false);
  assert.equal(parse('method:po').matches(order), false);
  for (const status of ['42', '4x', '0xx', '4222', 'foo', '2xx']) {
    assert.equal(parse(`status:${status}`).matches(order), false, status);
  }
  assert.equal(parse('replay').matches(order), false);
  assert.equal(parse('replay').matches({ ...order, replay: true }), true);
});

test('host and port filters agree with the destination including implicit web ports', () => {
  const local = { ...order, host: 'localhost:8787', protocol: 'HTTP' };
  assert.equal(parse('host:localhost:8787 method:POST').matches(local), true);
  assert.equal(parse('port:8787').matches(local), true);
  assert.equal(parse('host:localhost:878').matches(local), false);
  assert.equal(parse('host:localhost:8787').matches(order), false);
  assert.equal(parse('port:80').matches({ ...local, host: 'localhost' }), true);
  assert.equal(parse('host:[::1]:8787').matches({ ...local, host: '[::1]:8787' }), true);
  for (const protocol of ['HTTPS', 'WebSocket']) {
    assert.equal(parse('host:parcel.test:443').matches({ ...order, host: 'api.parcel.test', protocol }), true);
  }
  for (const invalid of ['0', '65536', '87.87', '8787x']) {
    assert.equal(parse('port:' + invalid).matches(local), false);
  }
  assert.equal(parse('port:').isEmpty, true);
});

test('header and body terms look at both messages and stay scoped to their content', () => {
  assert.equal(parse('header:x-request-id header:miss body:"must be positive" body:quantity').matches(order), true);
  assert.equal(parse('header:demo-order body:"must be positive').matches(order), true);
  assert.equal(parse('demo-order').matches(order), false);
  assert.equal(parse('quantity').matches(order), false);
  assert.equal(parse('body:demo-order').matches(order), false);
  assert.equal(parse('header:quantity').matches(order), false);
});

test('protocol presets use the fixture’s explicit transport', () => {
  assert.deepEqual(protocols, ['HTTP', 'HTTPS', 'WebSocket']);
  for (const protocol of protocols) {
    for (const filter of protocols) {
      assert.equal(parse(`protocol:${filter}`).matches({ ...order, protocol }), filter === protocol);
    }
  }
});

test('MIME presets recognize either message and allow a flow to match multiple types', () => {
  assert.deepEqual(types, ['JSON', 'Form', 'XML', 'JS', 'CSS', 'GraphQL', 'Document', 'Media', 'Other']);
  const examples = {
    JSON: 'Application/Vnd.Parcel+JSON; charset=UTF-8', Form: 'multipart/form-data; boundary=abc',
    XML: 'application/soap+xml', JS: 'application/ecmascript', CSS: 'text/css',
    GraphQL: 'application/graphql-response+json', Document: 'application/pdf', Media: 'image/png'
  };
  for (const [type, mime] of Object.entries(examples)) {
    for (const side of ['requestHeaders', 'responseHeaders']) {
      const flow = { ...order, requestHeaders: {}, responseHeaders: {}, [side]: { 'cOnTeNt-TyPe': mime } };
      assert.equal(parse(`type:${type}`).matches(flow), true, `${side}: ${mime}`);
      assert.equal(parse('type:other').matches(flow), false, mime);
    }
  }
  const mixed = { ...order, responseHeaders: { 'Content-Type': 'application/xhtml+xml' } };
  for (const type of ['json', 'xml', 'document']) assert.equal(parse(`type:${type}`).matches(mixed), true);
  assert.equal(parse('type:other').matches({ ...order, requestHeaders: {} }), true);
});

test('GraphQL endpoint matching checks the path separately from MIME and query parameters', () => {
  const endpoint = { ...order, requestHeaders: {} };
  for (const path of ['/graphql?operation=lookup', '/api/GraphQL/']) {
    assert.equal(parse('type:graphql').matches({ ...endpoint, path }), true);
    assert.equal(parse('type:other').matches({ ...endpoint, path }), false);
  }
  for (const path of ['/lookup?next=/graphql', '/graphqlish']) {
    assert.equal(parse('type:graphql').matches({ ...endpoint, path }), false);
    assert.equal(parse('type:other').matches({ ...endpoint, path }), true);
  }
});

test('system filtering still includes locally sent replays', () => {
  const query = parse('system:hide protocol:https type:json status:4xx');
  assert.equal(query.matches(order), true);
  assert.equal(query.matches({ ...order, system: true }), false);
  assert.equal(query.matches({ ...order, system: true, replay: true }), true);
  assert.equal(query.matches({ ...order, status: 201, system: true, replay: true }), false);
});
