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
const { interactionId, sessionId, satellite, device, area } = admission;
const binding = { satellite, device, area };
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
  const admissions = new Admissions([binding]);
  const task = consume(channel, admissions, backend, tracker);
  channel.push(frame.subarray(0, 3));
  channel.push(Buffer.concat([frame.subarray(3), data]));
  channel.push(null);
  await task;
  assert.deepEqual(seen, expected ? ['warm','dispatch','abort',sessionId] : ['warm',sessionId]);
  assert.ok(channel.destroyed);
  assert.throws(() => admissions.admit(frame), /spent/);
}

assert.throws(() => new Admissions([{...binding, device:'foreign'}]).admit(frame));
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
const tracker = new SessionTracker(() => 1);
const handler = createHandler({}, tracker, { error: assert.fail },
                              { issue: () => phone });
async function post(url, body, route = handler) {
  return new Promise((resolve, reject) => {
    let status;
    route({ method: 'POST', url, headers: {}, async *[Symbol.asyncIterator]() {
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

// Two household conversations can hold separate backend sessions while the
// phone uses its original public handler. Keep one open through the other's teardown.
const other = {satellite:'sat.two', device:'two', area:'kitchen'};
for (const invalid of [[], [binding, binding], [binding, {...other, device}],
                       [binding, {...other, satellite}], [{...other, area:''}],
                       [{...other, surface:'phone'}]]) {
  assert.throws(() => new Admissions(invalid));
}
const rooms = new Admissions([binding, other]);
assert.equal(rooms.capacity, 2);

function prelude(target, id) {
  const next = {...admission, ...target, interactionId:id, room:'house-v1-' + id,
                participant:'adapter-' + id, sessionId:'voice-house-v1-' + id};
  const body = Buffer.from(JSON.stringify({version:1, generation:1, admission:next}));
  const size = Buffer.alloc(4);
  size.writeUInt32BE(body.length);
  return Buffer.concat([size, body]);
}
const secondFrame = prelude(other, responseId);
const nextFrame = prelude(binding, '00000000-0000-0000-0000-000000000003');
const closed = [];
const warmed = [];
const dispatched = new Map();
const both = Promise.withResolvers();
const backend = {
  async [housePrestart](target) { warmed.push(target); },
  async [houseDispatch](request, signal) {
    dispatched.set(request.admission.sessionId, signal);
    if (dispatched.size === 2) both.resolve();
    return [];
  },
  async closeSession(id) { closed.push(id); },
};

function openRoom(data) {
  const socket = new Duplex({read() {}, write(_data, _enc, done) {done();}});
  socket.setTimeout = () => socket;
  socket.push(data);
  const done = consume(socket, rooms, backend, tracker);
  const {admission: target} = JSON.parse(data.subarray(4).toString());
  socket.push(JSON.stringify({kind:'dispatch', interactionId:target.interactionId,
    responseId, request:{admission:target, text:'synthetic'}}) + '\n');
  return async () => { socket.push(null); await done; };
}

assert.throws(() => rooms.admit(prelude({...other, area}, responseId)));
const closeOne = openRoom(frame);
const closeTwo = openRoom(secondFrame);
await both.promise;
assert.deepEqual(new Set(dispatched.keys()), new Set(warmed.map(x => x.sessionId)));
assert.deepEqual(warmed.map(x => x.area), [area, other.area]);
assert.throws(() => rooms.admit(nextFrame), /unavailable/);
assert.throws(() => rooms.admit(prelude(other, interactionId)), /spent/);
assert.deepEqual(await post('/v1/voice/token', {}), [200, JSON.stringify(phone) + '\n']);

// The personal endpoint assigns the room. Exercise the installed issuer
// in memory with a dummy signer, without calling the deployed voice service.
const { createTokenIssuer } = await import(root + '/mentat/src/voicetoken.ts');
const personal = [];
const contexts = [];
const issuer = createTokenIssuer({
  url: 'wss://signal.invalid', apiKey: 'fixture', apiSecret: 'unused',
}, { sign: () => 'synthetic' });
const personalHandler = createHandler({
  async prestartVoiceSession(id) {
    personal.push(id);
    return true;
  },
}, tracker, { error: assert.fail, warn: assert.fail }, {
  issue(context) {
    contexts.push(context);
    return issuer.issue(context);
  },
});
async function personalCall(context) {
  const [status, bytes] = await post('/v1/voice/token', {context}, personalHandler);
  assert.equal(status, 200);
  const {room, url} = JSON.parse(bytes);
  assert.equal(url, 'wss://signal.invalid');
  assert.match(room, /^android-.+/);
  const id = 'voice-' + room;
  assert.ok(personal.includes(id));
  assert.ok(!dispatched.has(id));
  tracker.beginTurn(id);
  return id;
}
const phoneId = await personalCall({time_zone:'America/Los_Angeles', driving:true});
const desktopId = await personalCall({time_zone:'America/Los_Angeles'});
assert.notEqual(phoneId, desktopId);
assert.deepEqual(contexts, [
  {timeZone:'America/Los_Angeles', driving:true}, {timeZone:'America/Los_Angeles'},
]);
await closeOne();
assert.deepEqual(closed, [sessionId]);
assert.ok(dispatched.get(sessionId).aborted);
assert.ok(!dispatched.get(warmed[1].sessionId).aborted);
tracker.endTurn(desktopId);
assert.deepEqual(tracker.expireIdle(0).filter(id => personal.includes(id)), [desktopId]);
assert.ok(!dispatched.get(warmed[1].sessionId).aborted);
assert.throws(() => rooms.admit(frame), /spent/);
const closeNext = openRoom(nextFrame);
assert.throws(() => rooms.admit(prelude(other, '00000000-0000-0000-0000-000000000004')), /unavailable/);
await closeTwo();
await closeNext();
assert.deepEqual(closed, warmed.map(x => x.sessionId));
tracker.endTurn(phoneId);
assert.deepEqual(tracker.expireIdle(0).filter(id => personal.includes(id)), [phoneId]);
console.log('Separate phone and desktop sessions during two synthetic household turns');
