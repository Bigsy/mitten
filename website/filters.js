// Match the native traffic query for the demo's decoded sample exchanges.
const trafficFilters = (() => {
  const protocols = Object.freeze(['HTTP', 'HTTPS', 'WebSocket']);
  const mimeMatches = {
    JSON: mime => /^(application|text)\/(json|[^/]+\+json)$/.test(mime),
    Form: mime => ['application/x-www-form-urlencoded', 'multipart/form-data'].includes(mime),
    XML: mime => /^(application|text)\/(xml|[^/]+\+xml)$/.test(mime),
    JS: mime => ['text/javascript', 'application/javascript', 'application/x-javascript',
      'text/ecmascript', 'application/ecmascript'].includes(mime),
    CSS: mime => mime === 'text/css',
    GraphQL: mime => ['application/graphql', 'application/graphql+json',
      'application/graphql-response+json'].includes(mime),
    Document: mime => ['text/html', 'application/xhtml+xml', 'application/pdf', 'text/plain',
      'application/msword', 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'].includes(mime),
    Media: mime => /^(image|audio|video)\//.test(mime)
  };
  const types = Object.freeze([...Object.keys(mimeMatches), 'Other']);
  const choices = new Map([['protocol', protocols], ['type', types], ['system', ['hide']]]);
  const whitespace = /\p{White_Space}/u;

  function tokenize(query) {
    const tokens = [];
    let text = '';
    let separator = -1;
    let start = 0;
    let quoted = false;

    function finish(end) {
      if (text) tokens.push({ text, separator, start, end });
      text = '';
      separator = -1;
    }

    for (let index = 0; index < query.length; index += 1) {
      const character = query[index];
      if (character === '"') {
        quoted = !quoted;
      } else if (!quoted && whitespace.test(character)) {
        finish(index);
        start = index + 1;
      } else {
        if (!quoted && character === ':' && separator === -1) separator = text.length;
        text += character;
      }
    }
    finish(query.length);
    return tokens;
  }

  function mimeType(headers) {
    const entry = Object.entries(headers ?? {}).find(([name]) => name.toLowerCase() === 'content-type');
    return entry ? entry[1].split(';', 1)[0].trim().toLowerCase() : '';
  }

  function matchesType(flow, type) {
    const path = flow.path.split(/[?#]/, 1)[0];
    if ((type === 'GraphQL' || type === 'Other') && /\/graphql\/?$/i.test(path)) return type === 'GraphQL';
    const mimes = [mimeType(flow.requestHeaders), mimeType(flow.responseHeaders)];
    if (type === 'Other') return !mimes.some(mime => Object.values(mimeMatches).some(match => match(mime)));
    return mimes.some(mimeMatches[type]);
  }

  function contains(text, value) {
    return text?.toLowerCase().includes(value) ?? false;
  }

  function bodyText(body) {
    return typeof body === 'string' ? body : JSON.stringify(body, null, 2);
  }

  function matchesText(flow, value) {
    const scheme = flow.protocol === 'WebSocket' ? 'wss' : flow.protocol.toLowerCase();
    const failed = (flow.status >= 400 && flow.status <= 599) || flow.error != null;
    const pending = flow.status == null && flow.error == null;
    let status = flow.status ?? (pending ? '…' : 'Error');
    if (flow.status != null && flow.statusReason) status += ` ${flow.statusReason}`;
    return contains([flow.app, `${scheme}://${flow.host}${flow.path}`, flow.method, status,
      flow.error, flow.replay ? 'replay' : null, pending ? 'pending' : null, failed ? 'failed' : null].join('\n'), value);
  }

  function matchesPort(flow, value) {
    if (!/^\d+$/.test(value)) return false;
    const port = Number(value);
    const explicit = /:(\d+)$/.exec(flow.host);
    const destination = explicit ? Number(explicit[1]) : flow.protocol === 'HTTP' ? 80 : 443;
    return port > 0 && port <= 65535 && port === destination;
  }

  function matchesHost(flow, value) {
    const parts = /^(\[[^\]]+\]|[^:]+):(\d+)$/.exec(value);
    const host = flow.host.replace(/:\d+$/, '');
    return parts ? contains(host, parts[1]) && matchesPort(flow, parts[2]) : contains(host, value);
  }

  const fieldMatches = new Map([
    ['app', (flow, value) => contains(flow.app, value)],
    ['host', matchesHost],
    ['port', matchesPort],
    ['method', (flow, value) => flow.method.toLowerCase() === value],
    ['status', (flow, value) => {
      if (/^[1-9]xx$/.test(value)) return Math.floor(flow.status / 100) === Number(value[0]);
      return /^[1-9]\d{2}$/.test(value) && flow.status === Number(value);
    }],
    ['header', (flow, value) => [flow.requestHeaders, flow.responseHeaders].some(headers =>
      Object.entries(headers ?? {}).some(([name, text]) => contains(name, value) || contains(text, value)))],
    ['body', (flow, value) => [flow.request, flow.response].some(body => contains(bodyText(body), value))]
  ]);

  function parse(query) {
    const quick = { protocol: null, type: null, system: null };
    const terms = [];
    let remainder = '';
    let cursor = 0;

    for (const token of tokenize(query)) {
      const { text, separator, start, end } = token;
      const field = separator < 0 ? '' : text.slice(0, separator).toLowerCase();
      const value = text.slice(separator + 1).toLowerCase();
      const options = choices.get(field);
      const match = fieldMatches.get(field);
      if ((options || match) && !value) continue;
      const choice = options?.find(option => option.toLowerCase() === value);
      if (choice) {
        quick[field] = choice;
        remainder += query.slice(cursor, start);
        // Remove the adjacent separator with each clause, retaining the other terms verbatim.
        cursor = end;
        if (end < query.length) cursor += query.startsWith('\r\n', end) ? 2 : 1;
        else if (whitespace.test(remainder.slice(-1))) remainder = remainder.slice(0, remainder.endsWith('\r\n') ? -2 : -1);
      } else {
        const literal = separator < 0 ? value : text.toLowerCase();
        terms.push(match ? flow => match(flow, value) : flow => matchesText(flow, literal));
      }
    }

    remainder += query.slice(cursor);
    const { protocol, type, system } = quick;
    const hideSystem = system === 'hide';
    return {
      protocol, type, hideSystem,
      isEmpty: !protocol && !type && !hideSystem && !terms.length,
      matches(flow) {
        return (!hideSystem || !flow.system || flow.replay === true)
          && (!protocol || flow.protocol === protocol)
          && (!type || matchesType(flow, type))
          && terms.every(match => match(flow));
      },
      withQuick({ protocol: nextProtocol = protocol, type: nextType = type, hideSystem: nextHideSystem = hideSystem } = {}) {
        return [nextProtocol && `protocol:${nextProtocol.toLowerCase()}`, nextType && `type:${nextType.toLowerCase()}`,
          nextHideSystem && 'system:hide', remainder].filter(Boolean).join(' ');
      }
    };
  }

  return { protocols, types, parse };
})();

if (typeof module !== 'undefined' && module.exports) module.exports = trafficFilters;
