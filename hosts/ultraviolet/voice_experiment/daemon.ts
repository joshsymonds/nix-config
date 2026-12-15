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

export function start(): never {
  throw new Error('daemon connector disabled');
}
