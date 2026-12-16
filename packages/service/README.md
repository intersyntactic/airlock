# is_airlock

The airlock: it follows the logbook, decides each action an agent loop
proposes under `is_airlock_api` and the rules in force, and writes the
decision back to `is_logbook`'s one writer over a
[`LogbookClient`](lib/src/logbook_client.dart). It carries out nothing
itself.

## How an allowed action reaches a driver

A decision is its own chain, attached to the proposal it decides.

- A **deny** is answered at once: the airlock writes `NothingRan` with
  the deny's reason, extending the decision, so the loop waiting on the
  proposal hears why.
- An **allow** names the driver that may run it and a `validUntil`. That
  driver takes it from the logbook with a `take` entry extending the
  decision, carries it out, and writes the outcome itself.
- An allow **no driver takes** is answered `NothingRan` by the airlock
  once its `validUntil` has passed, so the model hears that nothing ran
  and may propose it again. The logbook refuses that answer as `not-yet`
  until its own clock is past `validUntil`, and accepts a take until
  then, so the airlock writes it strictly after `validUntil` and again
  after each `not-yet`. Whichever of the take and the expiry lands first
  holds the chain.
- On a restart the airlock reads its decisions back. A deny with nothing
  after it is answered; an allow with nothing after it is expired from
  its own `validUntil`; a taken allow is its driver's to finish.

What the rules allow is the caller's to say, one ruling per kind of
reach, handed to `runAirlockService`; see `bin/flight_director_service.dart` for
the rulings the service uses.

## What the airlock does not do

Nor does this package hold the logbook itself: `is_logbook`'s one writer
does, for every sender, and this is one of its senders. Sending a prompt
to a model is not the airlock's job either: the agent loop writes each
turn to the logbook itself, and a model call's bytes are written by
whatever sends them, not by this package.

It no longer witnesses arrivals (Nick's ruling, 16 Nov): an incoming
event is written to the logbook by whoever puts it there — `teams_module`,
once events went on the bus — not by the airlock. A tool's effect is the
airlock's whole concern now. (If you're looking for the `Witness`/
`witness()`/`ArrivalSource` design that used to live here, see this
repo's git history before 19 Nov 2026.)

## Sending to the logbook

Every entry this package sends goes through
[`LogbookClient.send`](lib/src/logbook_client.dart), one entry at a
time, over `is_logbook_client`'s own `LogbookWriter` — the one reviewed
client, not a hand-rolled copy of its wire protocol. Most entries start
their own chain (`previous` null): a decision is its own, standalone
fact. A result extends the decision it follows, which `send`'s
`previous` is for; only the agent loop appends to a trajectory's own
chain.

`send` returns the written entry's `ObjectId`, or throws:

- `LogbookRefused` — the writer refused outright (a kind this process
  isn't listed for, chain bookkeeping failing, a malformed request).
  Nothing was added; safe to retry once whatever `why` names is fixed.
- `LogbookFailed` — the entry went in, but the writer isn't sure its
  object did, or there was no telling what happened at all. Sending the
  same fact again would risk writing it twice.

Never an id on a failure: a caller that cannot tell the two apart could
go on as though something had been written when nothing was, or send it
again when it already had.

## Running the airlock as its own service

`bin/flight_director_service.dart` runs the airlock as a logbook subscriber:
building one [`Trajectory`](lib/src/trajectory.dart) per path from its
`event-admitted-to-mission` and `users-assigned-to-trajectory` entries,
and reacting to each `action-proposed-by-agent-loop` entry on a
trajectory's own chain by deciding it and writing the decision to the
logbook.

"The airlock has no door of its own": there is no listener here for a
loop to dial. A loop only ever proposes through the logbook.

```
FLIGHT_DIRECTOR_LOGBOOK_SOCKET=/run/intersyntactic-logbook/writer.sock \
FLIGHT_DIRECTOR_LOGBOOK_READ_SOCKET=/run/intersyntactic-logbook/reader.sock \
FLIGHT_DIRECTOR_MODEL_DRIVER_USERS=/etc/flight-director/model-driver-users.json \
FLIGHT_DIRECTOR_PROPOSALS_ENABLED=1 \
  dart run bin/flight_director_service.dart
```

`bin/flight_director_service.dart`'s doc comment says what each variable holds.
The logbook's read grant for the airlock's user must include every kind
`kindsTheAirlockReads` names (`dart run bin/subscribed_kinds.dart` prints
them), among them its own `airlock-decision-on-action` entries and the
drivers' `take` entries, which a restart reads back.

This binary holds no logbook of its own, so it needs no code hash and
nothing from a compiled-build story of its own — that concern belongs
entirely to the writer service's own build. `SIGTERM`/`SIGINT` stop it
accepting new proposals once the current one finishes.

## Pin

`is_airlock_api`, `is_effects`, `is_flight_rules`, `is_logbook` and
`is_logbook_client` are all hosted on pub.dev. `is_teams_module` is
git-pinned — see `pubspec.yaml`. `publish_to: none` until Nick says go;
nothing here has asked for that yet.
