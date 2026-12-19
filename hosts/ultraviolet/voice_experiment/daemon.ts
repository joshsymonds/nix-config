import type { HouseAdmission } from './mentat/src/house-session.ts';
import { HouseChannel } from './mentat/src/house-channel.ts';

export const maxBootstrap = 4096;
export interface Bootstrap {
  version: 1;
  generation: number;
  admission: HouseAdmission;
}

// Called only on an authenticated broker stream with an independent binding.
// Consume exactly one length-prefixed prelude before handing off NDJSON.
export function bootstrap(frame: Buffer, trusted: Bootstrap): HouseChannel {
  if (frame.length <= 4 || frame.length > maxBootstrap + 4 ||
      frame.readUInt32BE() !== frame.length - 4 || trusted.version !== 1 ||
      !Number.isSafeInteger(trusted.generation) || trusted.generation <= 0 ||
      !frame.subarray(4).equals(Buffer.from(JSON.stringify({
        version: 1, generation: trusted.generation, admission: trusted.admission,
      })))) throw new Error('invalid bootstrap');
  return new HouseChannel(trusted.admission);
}

import { createServer, type Socket } from 'node:net';
import { chmodSync, chownSync, readFileSync, rmSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { serveHouseChannel } from './mentat/src/house-channel.ts';

type Backend = Parameters<typeof serveHouseChannel>[1];
type Tracker = Parameters<typeof serveHouseChannel>[2];
type Device = Pick<HouseAdmission, 'satellite' | 'device' | 'area'>;

// Only the grant-owning broker may supply the interaction nonce. Neither
// dispatch nor a second prelude can install or change the binding.
export class Admissions {
  private used = new Set<string>();
  private devices = new Map<string, Device>();
  private active = new Map<string, HouseAdmission>();

  constructor(devices: Device[]) {
    if (!Array.isArray(devices) || !devices.length) throw Error('empty allowlist');
    const ids = new Set<string>();
    for (const { satellite, device, area, ...extra } of devices) {
      if (Object.keys(extra).length || [satellite, device, area].some(
        v => typeof v !== 'string' || !v || v.trim() !== v || /[\p{C}\p{Z}]/u.test(v.replaceAll(' ', ''))
      ) || this.devices.has(satellite) || ids.has(device)) throw Error('invalid allowlist');
      ids.add(device);
      this.devices.set(satellite, { satellite, device, area });
    }
  }

  get capacity() { return this.devices.size; }

  admit(frame: Buffer): HouseAdmission {
    const { generation, admission: { interactionId: id, satellite } } =
      JSON.parse(new TextDecoder('utf8', { fatal: true }).decode(frame.subarray(4)));
    if (this.used.has(id) || this.used.size >= 65536) throw Error('spent');
    const device = this.devices.get(satellite);
    if (!device || this.active.has(satellite)) throw Error('unavailable');
    const admission: HouseAdmission = {
      version: 'house-v1', interactionId: id, room: `house-v1-${id}`,
      participant: `adapter-${id}`, sessionId: `voice-house-v1-${id}`,
      satellite: device.satellite, device: device.device, area: device.area,
      surface: 'home-assistant', approval: 'household',
    };
    bootstrap(frame, { version: 1, generation, admission });
    this.used.add(id);
    this.active.set(satellite, admission);
    return admission;
  }

  release(admission: HouseAdmission) {
    if (this.active.get(admission.satellite) === admission) this.active.delete(admission.satellite);
  }
}

export async function consume(socket: Socket, admissions: Admissions,
                              backend: Backend, tracker: Tracker) {
  let size = 4;
  let header: Buffer | undefined;
  // read(n) leaves even a coalesced first dispatch on the same stream.
  while (true) {
    const bytes = socket.read(size);
    if (bytes === null) {
      if (socket.destroyed || socket.readableEnded) throw Error('closed');
      await new Promise<void>((resolve, reject) => {
        const cleanup = () => {
          socket.off('readable', ready);
          socket.off('close', closed);
          socket.off('end', closed);
        };
        const ready = () => { cleanup(); resolve(); };
        const closed = () => { cleanup(); reject(Error('closed')); };
        socket.once('readable', ready).once('close', closed).once('end', closed);
      });
    } else if (header) {
      const trusted = admissions.admit(Buffer.concat([header, bytes]));
      try {
        socket.setTimeout(0);
        await serveHouseChannel(trusted, backend, tracker, socket);
        return;
      } finally {
        // Hold this device through backend cleanup, including cancelled tools.
        admissions.release(trusted);
      }
    } else {
      header = bytes;
      size = bytes.readUInt32BE();
      if (!size || size > maxBootstrap) throw Error('size');
    }
  }
}

// Node 24 has no JS SO_PEERCRED API. Pass just the accepted fd to a
// short-lived local helper with an empty environment, before reading.
export function peer(socket: Socket, account: string): boolean {
  const fd = (socket as Socket & { _handle: { fd: number } })._handle.fd;
  return spawnSync(import.meta.dirname + '/python', ['-I', '-c', `
import socket, struct, pwd, sys
uid = struct.unpack("3i", socket.socket(fileno=3).getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1]
sys.exit(uid != pwd.getpwnam(sys.argv[1]).pw_uid)
`, account], { env: {}, timeout: 1000, stdio: ['ignore','ignore','ignore',fd] }).status === 0;
}

export function start(backend: Backend, tracker: Tracker) {
  if (!backend || !tracker) throw Error('disabled');
  const path = '/run/living-room-voice/daemon.sock';
  const inventory = '/etc/living-room-voice/devices.json';
  // Invalid household configuration must not prevent phone service startup.
  let admissions: Admissions;
  let snapshot: string;
  try {
    snapshot = readFileSync(inventory, 'utf8');
    admissions = new Admissions(JSON.parse(snapshot));
  } catch {
    return () => {};
  }
  const active = new Set<Socket>();
  const listener = createServer(socket => {
    socket.on('error', () => socket.destroy());
    if (active.size >= admissions.capacity) return socket.destroy();
    active.add(socket);
    const deadline = setTimeout(() => socket.destroy(), 120000);
    socket.setTimeout(5000, () => socket.destroy());
    void (async () => {
      if (!peer(socket, 'voice-broker')) return;
      // A changed or revoked binding needs a fresh service configuration.
      if (readFileSync(inventory, 'utf8') !== snapshot) return;
      await consume(socket, admissions, backend, tracker);
    })().catch(() => socket.destroy()).finally(() => {
      clearTimeout(deadline);
      socket.destroy();
      active.delete(socket);
    });
  });
  const stop = () => {
    for (const socket of active) socket.destroy();
    if (listener.listening) listener.close();
  };
  listener.on('error', stop);
  try {
    rmSync(path, { force: true });
    listener.listen(path, () => {
      try {
        const group = readFileSync('/etc/group', 'utf8').split('\n').find(x => x.startsWith('voice-channel:'));
        if (!group) throw Error('missing group');
        chownSync(path, process.getuid(), Number(group.split(':')[2]));
        chmodSync(path, 0o660);
      } catch { stop(); }
    });
  } catch { stop(); }
  return stop;
}
