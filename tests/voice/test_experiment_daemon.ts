import assert from 'node:assert/strict';
import { Duplex } from 'node:stream';
import { readFileSync } from 'node:fs';
import { createServer, createConnection } from 'node:net';
import { userInfo } from 'node:os';

const root = process.env.CONNECTOR;
const { Admissions, consume, peer } = await import(root + '/daemon.ts');
const { houseDispatch, housePrestart } = await import(root + '/mentat/src/house-session.ts');
const { SessionTracker } = await import(root + '/mentat/src/server.ts');
const { toWireLine } = await import(root + '/mentat/src/wire.ts');

const frame = readFileSync(0);
const { admission } = JSON.parse(frame.subarray(4).toString());
const { interactionId, sessionId } = admission;
const responseId = '00000000-0000-0000-0000-000000000002';
const line = (id: string) => JSON.stringify({
  kind: 'dispatch', interactionId: id, responseId,
  request: { admission, text: 'private-test-only' },
}) + '\n';

async function exchange(data: Buffer, expected: number) {
  const seen: string[] = [];
  const tracker = new SessionTracker(() => 1);
  const backend = {
    async [housePrestart](trusted) {
      assert.deepEqual(trusted, admission);
      seen.push('warm');
    },
    async [houseDispatch](request, signal) {
      assert.deepEqual(request.admission, admission);
      seen.push('dispatch');
      signal.addEventListener('abort', () => seen.push('abort'));
      return [];
    },
    async closeSession(id) { seen.push(id); },
  };
  const channel = new Duplex({ read() {}, write(_chunk, _enc, done) { done(); } });
  channel.setTimeout = () => channel;
  const admissions = new Admissions();
  const task = consume(channel, admissions, admission, backend, tracker);
  channel.push(frame.subarray(0, 3));
  channel.push(Buffer.concat([frame.subarray(3), data]));
  channel.push(null);
  await task;
  assert.deepEqual(seen, expected ? ['warm','dispatch','abort',sessionId] : ['warm',sessionId]);
  assert.ok(channel.destroyed);
  assert.throws(() => admissions.admit(frame, admission), /spent/);
}

assert.throws(() => new Admissions().admit(frame, {...admission, device:'foreign'}));
await exchange(Buffer.from(line(interactionId)), 1);
await exchange(Buffer.from(line(responseId)), 0);
await exchange(Buffer.from(line(interactionId).replace('private-test-only', 'x'.repeat(65537))), 0);
assert.equal(toWireLine({kind:'toolResult',tool:'lamp',content:'ok'}),
             '{"kind":"tool_result","tool":"lamp","content":"ok"}');

// Real kernel peer identity, no timers and no daemon listener on the host.
await new Promise((resolve, reject) => {
  const server = createServer(socket => {
    try {
      assert.equal(peer(socket, userInfo().username), true);
      assert.equal(peer(socket, 'nonexistent-private-test-user'), false);
      resolve(undefined);
    } catch (error) { reject(error); }
    finally { socket.destroy(); server.close(); }
  });
  server.once('error', reject);
  server.listen('peer.sock', () => createConnection('peer.sock').once('error', reject));
});

// Replay public requests through the installed handler while the private
// interaction is spent. The phone grant must have exactly its original bytes.
const { createHandler } = await import(root + '/mentat/src/server.ts');
const phone = { token: 'fixture', room: 'office', url: 'wss://phone.invalid', expires_at: 'synthetic' };
const handler = createHandler({}, new SessionTracker(() => 0), { error: assert.fail },
                              { issue: () => phone });
async function post(url, body) {
  return new Promise((resolve, reject) => {
    let status;
    handler({ method: 'POST', url, async *[Symbol.asyncIterator]() {
      yield Buffer.from(JSON.stringify(body));
    }}, {
      writeHead(code) { status = code; },
      end(bytes) { resolve([status, bytes]); },
      destroy() { reject(Error('unexpected disconnect')); },
    });
  });
}
assert.deepEqual(await post('/v1/conversation', {session_id: sessionId, text: 'private-test-only'}),
                 [400, '{"error":"reserved household session"}\n']);
assert.deepEqual(await post('/v1/voice/token', {admission}), [200, JSON.stringify(phone) + '\n']);
