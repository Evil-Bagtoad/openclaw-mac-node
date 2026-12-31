const { WebSocketServer } = require('ws');
const { existsSync, writeFileSync } = require('node:fs');
const assert = require('node:assert/strict');
const server = new WebSocketServer({ host: '127.0.0.1', port: 0 });
const dir = process.env.CLAWLINK_E2E;
server.on('listening', () => writeFileSync(`${dir}/port`, String(server.address().port)));
server.on('connection', socket => {
  const send = frame => socket.send(JSON.stringify(frame));
  const event = (event, payload) => send({ type: 'event', event, payload });
  const file = { folder: require('node:fs').readFileSync(`${dir}/selected-path`, 'utf8'), name: 'project/src/sample.txt' };
  const lookup = ['system.which', { bins: ['ls'] }];
  const cases = [lookup, [...lookup, data => assert.match(data.bins.ls, /\/bin\/ls$/)], lookup,
    ['clawlink.system.info', {}, data => assert.ok(data.macOS && Number(data.processors) > 0)],
    ['clawlink.file.write', {...file, text: 'sample'}, data => assert.deepEqual(data, {})],
    ['clawlink.file.read', file, data => assert.equal(data.text, 'sample')],
    ['clawlink.file.read', file],
    ['clawlink.file.delete', file, data => assert.deepEqual(data, {})],
    ['clawlink.terminal.fixed', {command: '/usr/bin/uname -m'}, data => assert.match(data.stdout.trim(), /^(arm64|x86_64)$/)],
    lookup,
    ['clawlink.command.run', {executable: '/usr/bin/printf', arguments: ['%s', 'hello world'], directory: '/'},
      data => assert.equal(data.stdout, 'hello world')],
    ['clawlink.system.info', {}],
    ['clawlink.folder.list', {folder:file.folder, name:'project/src'}, data => assert.deepEqual(data, {entries:[]})]];
  let index = 0;
  let cancelDeadline;
  const request = () => {
    const id = `check-${index}`;
    event('node.invoke.request', {
      id, nodeId: 'fixture', command: cases[index][0],
      paramsJSON: JSON.stringify(cases[index][1]), timeoutMs: 10000,
    });
    if (id !== 'check-9') return;
    const started = performance.now();
    const timer = setInterval(() => {
      assert.ok(performance.now() - started < 6000, 'Approval panel did not appear');
      if (!existsSync(`${dir}/prompt-ready`)) return;
      clearInterval(timer);
      cancelDeadline = started + 8000;
      event('node.invoke.cancel', { invokeId: id, nodeId: 'fixture' });
    }, 25);
  };
  event('connect.challenge', { nonce: 'clawlink-mac-fixture', ts: Date.now() });
  socket.on('message', raw => {
    const { id, method, params } = JSON.parse(raw.toString());
    if (method === 'connect') {
      assert.equal(params.role, 'node');
      assert.ok(params.commands.includes('system.which'));
      assert.ok(params.commands.includes('clawlink.command.run'));
      assert.ok(params.commands.includes('clawlink.folder.list'));
      send({ type: 'res', id, ok: true, payload: {
        type: 'hello-ok', protocol: params.maxProtocol, server: { version: 'test', connId: 'test' },
        features: { methods: ['node.invoke.result'], events: ['node.invoke.request', 'node.invoke.cancel'], capabilities: [] },
        snapshot: { presence: [{ts: 1}], health: {}, stateVersion: { presence: 0, health: 0 }, uptimeMs: 0 },
        policy: { maxPayload: 1048576, maxBufferedBytes: 1048576, tickIntervalMs: 30000 }, auth: {},
      }});
      setTimeout(request, 1200);
      return;
    }
    if (id) send({ type: 'res', id, ok: true, payload: {} });
    if (method !== 'node.invoke.result') return;
    assert.equal(params.id, `check-${index}`);
    if (params.id === 'check-9') {
      assert.ok(cancelDeadline, 'Lookup finished before cancellation');
      assert.ok(performance.now() < cancelDeadline, 'Cancellation must finish before the panel timeout');
    }
    assert.equal(params.ok, !!cases[index][2]);
    if (params.ok) cases[index][2](JSON.parse(params.payloadJSON));
    else { assert.equal(params.payloadJSON, undefined); assert.equal(params.payload, undefined); }
    if (++index < cases.length) request();
    else writeFileSync(`${dir}/complete`, 'denied allowed revoked');
  });
});
