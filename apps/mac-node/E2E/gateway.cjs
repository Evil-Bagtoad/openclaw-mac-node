const { WebSocketServer } = require('ws');
const { writeFileSync } = require('node:fs');
const assert = require('node:assert/strict');
const server = new WebSocketServer({ host: '127.0.0.1', port: 0 });
const dir = process.env.CLAWLINK_E2E;
server.on('listening', () => writeFileSync(`${dir}/port`, String(server.address().port)));
server.on('connection', socket => {
  const send = frame => socket.send(JSON.stringify(frame));
  const event = (event, payload) => send({ type: 'event', event, payload });
  const cases = [false, true, false];
  let index = 0;
  const request = () => event('node.invoke.request', {
    id: `check-${index}`, nodeId: 'fixture', command: 'system.which',
    paramsJSON: JSON.stringify({ bins: ['ls'] }), timeoutMs: 10000,
  });
  event('connect.challenge', { nonce: 'clawlink-mac-fixture', ts: Date.now() });
  socket.on('message', raw => {
    const { id, method, params } = JSON.parse(raw.toString());
    if (method === 'connect') {
      assert.equal(params.role, 'node');
      assert.ok(params.commands.includes('system.which'));
      send({ type: 'res', id, ok: true, payload: {
        type: 'hello-ok', protocol: params.maxProtocol, server: { version: 'test', connId: 'test' },
        features: { methods: ['node.invoke.result'], events: ['node.invoke.request'], capabilities: [] },
        snapshot: { presence: [{ts: 1}], health: {}, stateVersion: { presence: 0, health: 0 }, uptimeMs: 0 },
        policy: { maxPayload: 1048576, maxBufferedBytes: 1048576, tickIntervalMs: 30000 }, auth: {},
      }});
      setTimeout(request, 1200);
      return;
    }
    if (id) send({ type: 'res', id, ok: true, payload: {} });
    if (method !== 'node.invoke.result') return;
    assert.equal(params.id, `check-${index}`);
    assert.equal(params.ok, cases[index]);
    if (params.ok) assert.match(JSON.parse(params.payloadJSON).bins.ls, /\/bin\/ls$/);
    else { assert.equal(params.payloadJSON, undefined); assert.equal(params.payload, undefined); }
    if (++index < cases.length) request();
    else writeFileSync(`${dir}/complete`, 'denied allowed revoked');
  });
});
