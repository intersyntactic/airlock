# is_flight_director_service

The flight director: it follows the logbook, decides each action an agent
loop proposes under the rules in force and the trajectory's own makeup, and
writes the decision back to `is_logbook`'s one writer over a
[`LogbookClient`](lib/src/logbook_client.dart). It carries out nothing
itself.

How it decides is `is_flight_director_deciding` (`packages/deciding`), and
the entries it writes are `is_flight_director_entries` (`packages/entries`,
published). This package is the service around them: what it reads from the
logbook, the rulings it hands deciding, and the writes.

## How an allowed action reaches a driver

A decision is its own chain, attached to the proposal it decides.

- A **deny** is answered at once: the flight director writes `NothingRan`
  with the deny's reason, extending the decision, so the loop waiting on
  the proposal hears why.
- An **allow** names the driver that may carry it out and a `validUntil`.
  A file or program allow goes to the driver user of the trajectory's suit,
  named for the flight director's agency. That driver takes it from the
  logbook with a `take` entry extending the decision, carries it out, and
  writes the outcome itself.
- An allow **no driver takes** is answered `NothingRan` by the flight
  director once its `validUntil` has passed, so the model hears that
  nothing ran and may propose it again. The logbook refuses that answer as
  `not-yet` until its own clock is past `validUntil`, and accepts a take
  until then, so the flight director writes it strictly after `validUntil`
  and again after each `not-yet`. Whichever of the take and the expiry
  lands first holds the chain.
- On a restart the flight director reads its decisions back. A deny with
  nothing after it is answered; an allow with nothing after it is expired
  from its own `validUntil`; a taken allow is its driver's to finish.

What the rules allow is the caller's to say, one ruling per kind of action,
handed to `runFlightDirectorService`; `GrantsReaches` in
[`decide_reach.dart`](lib/src/decide_reach.dart) holds the rulings the
service uses.

## What it reads

Each trajectory is built from the docking station's
`event-admitted-to-mission` entry, which carries its makeup and where its
posts go, and the deck chief's `users-assigned-to-trajectory`, which
assigns a suit to the programs started for it. A proposal that arrives
before both is held until they do, or refused once the trajectory closes.

- A **run** is started from the folder its suit's program driver says it
  serves from, in that driver's `driver-process-serving` entry. Another
  agency's program driver is ignored.
- A **model call** is checked against the `model-request` and
  `model-request-piece` entries read from the call's own trajectory's chain,
  and no other.
- A **post** is drawn by the writer for its endpoint's kind:
  `is_teams_posting`'s for a Teams endpoint. An endpoint no writer claims
  is denied.
- A **call-settings choice** is judged against the newest rules version,
  for the trajectory its event was admitted onto (named by the delivery
  entry and the event's position in it).

## Sending to the logbook

Every entry goes through [`LogbookClient.send`](lib/src/logbook_client.dart),
one entry at a time, over `is_logbook_client`'s `LogbookWriter`. Most
entries start their own chain (`previous` null): a decision is its own fact.
An outcome extends the decision it follows, which `send`'s `previous` is
for; only the agent loop appends to a trajectory's own chain.

`send` returns the written entry's `ObjectId`, or throws:

- `LogbookRefused`: the writer refused outright. Nothing was added. Its
  `reach` says whether the refusal is about this entry alone or would
  refuse every write like it, which stops the service.
- `LogbookFailed`: there is no telling whether the entry went in. A
  decision or outcome is sent again with backoff, since the same bytes sent
  again are kept once.

## Running it

`bin/flight_director_service.dart` runs the flight director as a logbook
subscriber. There is no listener here for a loop to dial: a loop only
proposes through the logbook.

```
AGENCY=hart \
FLIGHT_DIRECTOR_LOGBOOK_SOCKET=/run/intersyntactic-logbook/writer.sock \
FLIGHT_DIRECTOR_LOGBOOK_READ_SOCKET=/run/intersyntactic-logbook/reader.sock \
FLIGHT_DIRECTOR_MODEL_DRIVER_USERS=/etc/flight-director/model-driver-users.json \
FLIGHT_DIRECTOR_PROPOSALS_ENABLED=1 \
  dart run bin/flight_director_service.dart
```

`bin/flight_director_service.dart`'s doc comment says what each variable
holds; a missing or invalid `AGENCY` exits 64. The logbook's read grant for
the flight director's user must include every kind
`kindsTheFlightDirectorReads` names (`dart run bin/subscribed_kinds.dart`
prints them), among them its own `flight-director-decision-on-action`
entries and the drivers' `take` entries, which a restart reads back.

`SIGTERM` stops it taking new entries once the one in hand is finished.

`publish_to: none`: the service is deployed from a tag, never published.
