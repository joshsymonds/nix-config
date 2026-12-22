# Private household transport

The service owner supplies a fresh generation and an absolute monotonic
deadline for each opt-in. The earlier HA deadlines still apply. The service
owner restricts `/run/living-room-voice/broker.sock` to HA and the broker
and `daemon.sock` to the broker and daemon. Use `UnixChannel(reader,
writer, expected_uid, clock)` on the HA end and `Broker.accept(reader,
writer, generation, deadline)` on the other. Both check Linux Unix peer
credentials before reading any frame. Neither module starts a listener on
import. Keep the broker instance across generations to reject replays.

Pass the signing key ID, secret bytes, speech key, expected binding tuple,
peer UIDs, eligibility predicate, timing callback, monotonic clock and Unix
grant clock to `Broker`. The HA side calls `bridge.connect` with the channel,
generation, clock, lifecycle and a keyword `turn` resolver. The resolver
returns the original HA Turn for the interaction and utterance, including
language, conversation ID and Context. Pass the returned room as both
`rooms` and `room` to the adapter and use the returned worker. Close an
unused channel on disarm. HA keeps ownership of verification, local effects,
routing, output and handback.

## Callback order

1. Admission consumes the exact verified command once within its startup
   deadline. The shared broker listener exchanges DeviceHello before
   standby and checks the same device again on Start. The isolated
   pre-bound Broker.accept test path uses Hello. All messages
   use the canonical versioned Envelope with a four-byte big-endian length
   bounded at 65536 bytes. The broker checks generation and binding before
   issuing the original HouseRooms grant.
2. Two new SDK clients join the same room at `ws://127.0.0.1:7880`.
   The adapter announces itself with a temporary empty data track so the
   server immediately sends the membership update. The track is removed
   before the Hello exchange and carries no payload.
   The service has its own room-scoped service identity and role. Both
   clients check local and remote attributes, metadata and SIDs. Membership
   changes and reconnects invalidate the pair. Reliable targeted Hello
   packets establish both directions. The service passes only the observed
   adapter to the released single-peer Membership check. Mic and Speaker
   take the same packet path. Each receive checks the SDK sender, pending
   bytes and membership before delivery.
3. The released worker admits the original grant with its issuing registry.
   Only then does its connector open daemon.sock, verify the daemon UID and
   send the length-prefixed trusted admission bootstrap. The daemon may
   start the isolated child here. It has no prompt or tool authority
   until the first eligible dispatch. The released
   PrivateDaemon owns subsequent LF-delimited traffic. Joined returns only
   the public identity and observation to HA.
4. HA sends the verified suffix first. Ordered mono signed little-endian
   16 kHz input is partitioned into 80–320 sample frames. A smaller fragment
   carries into the next input without padding. Revocation discards any
   incomplete fragment. No stream resumes across a disconnect.
5. Final calls Session.final once. Only explicit UNHANDLED reaches the
   household daemon. A handled spoken reply uses local synthesis without
   dispatch. Uncertainty ends the interaction. The worker's ID factory
   publishes Allocated before dispatch. HA matches the utterance, installs
   the Response and sends Ack. A retired allocation cannot be reactivated
   by a late Ack.
6. The broker limits output to eight outstanding writes. The HA reader,
   control loop and ordered speaker loop run independently with queues
   capped at 50. HA paces FLAC writes by sample duration and absorbs
   encoding and scheduling time within that interval. A stall of a frame
   or longer restarts the clock to avoid a burst. A successful write returns Progress with unknown playback
   for flow control. During playback a committed interruption cue retires
   the ID. A SpeechCancel carries the broker's relative detection time to
   HA, which records it in group 2 and passes an ordinary Cancel to the
   adapter. Other cancellations carry no speech evidence. Both start backend, provider and
   sink cancellation independently. HA drops stale output and flushes even
   during a blocked write. The released controller preserves known action
   results and uncertainty for the correction. There is no dispatch retry.
7. Complete ends production. HA drains earlier frames, ends the FLAC stream,
   waits for device idle and obtains sink bounds. Only a sink-confirmed
   count can establish played progress. HA echoes Complete only when
   routing allows a follow-up for that response. The worker checks eligibility
   before continuing. Unknown playout retires the rendered reply through
   interruption, preserving uncertainty. Otherwise HA tears down and
   hands back. EOF, loss, bad framing and timeouts fence the generation.

Timing callbacks receive sparse report-contract Timing updates by response
ordinal. Group 1 is relative to HA bridge creation and group 2 to broker
relay creation. Keep the epochs separate. Detection, cancellation and flush
are host observations. Device idle, queued bytes and write completion do
not establish acoustic endpoints. The callback receives no room identifiers,
credentials, text or media. No phone client, session or tracker is shared.
