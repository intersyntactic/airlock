# Changelog

## 0.15.0

- Posts to Slack: a trajectory whose conversation is in Slack posts
  through is_slack_posting ^0.2.0's `SlackPostRequests`, as
  `chat.postMessage` requests with the conversation's pinned fields and
  the text escaped so it pings no one.

## 0.14.0

Breaking. The airlock is the flight director, on the newest of everything
(r4).

- Decides through is_flight_director_deciding and writes
  is_flight_director_entries ^0.3.0 in place of is_airlock_api, with the
  post names: a trajectory's post endpoint and writer, `onPost`, and
  `onRun` in place of `onStart`.
- Reads `AGENCY`, the agency it decides for, and exits 64 when it is
  missing or invalid. Root's driver users are named for it, and every
  proposal on another agency's numbered suit is denied.
- A run is started from the folder its suit's program driver serves, read
  from that driver's `driver-process-serving` entry.
- A model call is checked against the model-request and piece entries read
  from its own trajectory's chain.
- The deck chief's assignment is read with is_deck_chief_entries ^0.4.0;
  a call-settings choice is matched to its event by delivery entry and
  position (is_docking_station_entries ^0.36.0).
- Posts to Teams are drawn by is_teams_posting ^0.1.1 in place of
  is_teams_module.
- A sign-in is an account throughout, on is_flight_director_entries ^0.4.0,
  is_flight_rules ^0.32.0 (rules tables in format `v5`),
  is_docking_station_entries ^0.37.0, is_teams_posting ^0.2.0 and the
  vocabularies' account releases.
- `Airlock` is `FlightDirectorEntryWriter`, `runAirlockService` is
  `runFlightDirectorService`, and `kindsTheAirlockReads` is
  `kindsTheFlightDirectorReads`.

## 0.13.1

- After a restart catches up, every decision still unanswered is
  finished in one pass, whatever `AIRLOCK_PROPOSALS_ENABLED` says: a
  deny is answered `NothingRan`, an untaken allow expires. With the
  flag set, a decision whose proposal arrived on no live trajectory was
  left unanswered for good; it is now answered.

## 0.13.0

Breaking. The airlock carries out nothing: every allow is a decision on
the logbook for its driver to take. Moves to is_airlock_api ^0.39.0,
is_logbook_client ^0.12.0, is_logbook_format ^0.5.2 and checked_json
^0.6.0, the r2 pins, and runs against is_logbook 0.12.

- A deny is answered `NothingRan` at once. An allow is left on its
  decision for its driver's `take`; one no driver takes is answered
  `allowExpired`, a `NothingRan`, once its `validUntil` has passed. The
  expiry is written strictly after `validUntil`, the first moment the
  logbook keeps it, and written again after a backoff while the logbook
  answers `not-yet`. A take landing first leaves it to the driver.
- A restart arms the expiry again for every allow it reads back with
  nothing extending it, from that allow's own `validUntil`, and leaves a
  taken allow to its driver. It no longer answers an allow
  `StoppedPartway`. With `AIRLOCK_PROPOSALS_ENABLED` unset it still
  finishes every decision it reads back unanswered: it expires each
  untaken allow and answers each deny.
- Reads `take`, and no longer reads `model-request`, `model-request-piece`,
  `file-request-granted`, `file-driver-serving`, `file-driver-stopped` or
  `file-request-taken`. Never writes `file-request-granted`.
- Gone: `Drivers` and `runAirlockService`'s `driversFor`, `Airlock`'s
  `entryOn` and `writeFileGrant`, `fileRequestGrantedKind`,
  `fileRequestGrantedToJson`, `Underway`, and `EntryIndex`'s stored
  bodies and `entryOn`. `Trajectory` takes only its id, writer and suit.
  `DecidesActionsAndWritesToTheLogbook.writeDecision` returns a
  `DecisionWrite`: `AllowKept` or `DenyKept`, each holding the decision
  and the entry it was kept as and made only by `Airlock.writeDecision`,
  or `DecisionRefused` with its `DecisionNotKept` reason.
  `Trajectory.consider` returns the same. `writeResult` is replaced by
  `answerDeny`, which takes a `DenyKept` and returns the `NothingRan` it
  kept, or null. New: `allowExpired`, and `runAirlockService`'s `startTimer`, whose
  waiting expiries are cancelled when the service returns, so none keeps
  the process alive after a stop.
- A model call's request is checked to be on its trajectory by the model
  driver that runs it, no longer by the airlock.
- `TrajectoryMakeup` is read with `ProposalCheck.none`: each proposal a
  given tool makes is decided by the rules when it arrives.
- Every web grant keeps the whole body its request asks for.
- Places is_logbook_format 0.5.2's `take-body`, `take-user-not-sender`
  and `driver-version-expected-body` with `expired`, as refusals of
  writes the airlock never sends.

## 0.12.1

- A stop signal ends the service during a logbook outage. A write waiting
  to retry gives up when `Airlock`'s new `stopRequested` completes, and
  throws `StoppedBeforeTheLogbookAnswered` out of `runAirlockService`. A
  restart answers what it left, as after a crash. The service binary
  feeds one SIGTERM watch to both, and a second SIGTERM ends it at once.

## 0.12.0

Moves to `is_airlock_api` ^0.34.1, `is_logbook_client` ^0.11.0 and
`is_logbook_format` ^0.5.0, with the vocabularies they need. Breaking.

- Deciding is `ProposalToDecide.decided`. A decision is a logbook
  `DecisionBody` attached to its proposal, and an allow is addressed to
  a driver with a valid-until time.
- The airlock no longer reaches any driver itself. The in-process
  program and web drivers and their release checks are gone, and every
  allow is answered `NothingRan` until drivers take decisions from the
  logbook. `AIRLOCK_MODEL_DRIVER_SOCKETS` is read only for each
  sign-in's driver user.
- The airlock reads its own `airlock-decision-on-action` entries back.
  On a restart, a decision with no outcome after it is answered (nothing
  ran after a deny; unknown after an allow), never decided again.
- A decision write the logbook refuses as `decided-again`,
  `mission-ended` or `trajectory-closed` is logged and the proposal
  counted as answered. Any other refusal still stops the service.
- An outcome answers the proposal of the decision chain it extends, not
  the proposal its body names.
- A `call-settings-chosen` entry in the backlog is judged only after
  the backlog is in, so one already judged is never judged again.
- An allow the logbook refuses because its trajectory closed or its
  mission ended is decided again as a deny with that reason, which the
  logbook keeps, so the loop waiting on it is answered.
- An unreadable rules version withdraws the one before it: every action
  is refused as having no rules entry until a readable version arrives.
- `Trajectory.stop()` and `stopped` are gone: nothing read the flag, so
  stopping refused nothing.
- A `file-request-taken` updates the grant its chain extends, not the
  one its body names. An older call-settings choice judged after a newer
  one was allowed no longer displaces it.
- A reply that drew no requests is answered `NothingRan`. A missing or
  unreadable `AIRLOCK_MODEL_DRIVER_SOCKETS` file exits 64.
- `writeDecision` returns `DecisionNotKept`, a closed set of three
  reasons. `LogbookRefused` carries the writer's `WriteRefusal`, not a
  string, and a write that lost the tip throws `LogbookNotTip`, apart
  from `LogbookFailed`. `writeFileGrantOutcome` is now
  `writeOutcomeExtending`, and it retries a failed write rather than
  reading it as answered elsewhere.

## 0.11.2

Moves to `is_logbook_client` ^0.9.0 and `is_logbook_format` ^0.2.3,
for infra's logbook 0.8.x window (client 0.9.0, format 0.2.3, is_relay
0.14.2, teams_module 0.0.31, web_address 0.1.4, ds-api 0.18.1, shapes
0.7.0, checked_json 0.5.0). Both moves are additive on the airlock's
side: client 0.9.0 restructures `WriteRefused` behind the same `why`
string getter airlock already reads; format 0.2.3 adds new `Kind`
constants and types for the unrelated dispatch-through-logbook work,
none of which airlock reads yet. `bin/subscribed_kinds.dart`'s output
is unchanged.

## 0.11.1

Relocks `is_web_address_vocabulary` to 0.1.4, matching every other
service in the logbook 0.8.0 window (docking_station 0.15.3, teams
0.0.32, github_relay 0.16.1, loop_launcher 0.10.0) — 0.11.0 had picked
up 0.1.5 incidentally from an unrelated `pub get`, which infra's
window preflight refuses.

## 0.11.0

Judges `call-settings-chosen` entries against the live rules version,
writing `AirlockAllowedCallSettingsChoice` or
`AirlockRefusedCallSettingsChoice`, and feeds an allowed choice into
`GrantsReaches` so a trajectory's next model call goes under its
newest allowed choice rather than always the starting model.

Moves to `is_logbook_client` ^0.8.0 and `is_logbook_format` ^0.2.0,
unblocked by `is_relay` 0.14.1 moving `is_teams_module`'s existing
dependency onto client 0.8.0 (no `is_teams_module` release needed).
The read socket now checks a reader's `reads:` grant by kind;
`LogbookReader.tip` returns `Future<ObjectId?>` (airlock never calls
`.tip(`).

Adds `bin/subscribed_kinds.dart`, printing the kinds airlock
subscribes to, for infra's deploy to check a `reads:` grant against
without hand-copying `kindsTheAirlockReads`.

Fixes `runAirlockService` hanging forever if the logbook subscription
ends cleanly with no SIGTERM in flight — `StreamGroup.merge` waits for
every merged stream to end, and the SIGTERM watch never does on its
own, so the service was left reading nothing instead of exiting for
systemd to restart it (issue #60).

## 0.10.1

Fixes the same live bug as 0.9.2: `kindsTheAirlockReads` had no
`model-request` or `model-request-piece`, so every model call failed
with `NothingRan("… is not in the logbook")`. Fixed by adding both
kinds to the set, with the same end-to-end regression test.

Moves to `is_logbook_client` ^0.6.0 (and `is_teams_module` ^0.0.31,
whose own move to `is_relay` ^0.14.0 is what resolves it) — 0.6.0
drops its re-exports of `Kind`, `ObjectId`, `EntryId` and
`TrajectoryId`, so every import of those now names the package that
actually defines it: `is_logbook_format` for `Kind`, `is_content_id`
for `ObjectId` (both now direct dependencies), `is_shapes` for the
other two (already was). No wire change.

## 0.10.0

Builds airlock's half of file-grants-through-the-logbook (fixes issue
#65): on an allowed `Reads`/`Writes`, airlock writes a
`file-request-granted` entry extending the decision's chain, rather
than denying every file action outright. A suit's driver is tracked
as serving under its own run (`$INVOCATION_ID`), and a new serving
under a different run ends whatever run was open before it, even
with no `file-driver-stopped` in between (a power loss) — keyed by
run, not suit alone, so a stale `stopped` for a superseded run can
never end the one open now.

Moves to the `is_shapes` 0.7 / `checked_json` 0.5 line: `is_airlock_api`
^0.29.1, `is_flight_rules` ^0.17.0, `is_docking_station_api` ^0.18.0,
`is_teams_module` ^0.0.30, `is_web_address_vocabulary` ^0.1.4,
`is_conversation_vocabulary` ^0.3.3, `is_model_vocabulary` ^0.5.1.
`is_shapes` drops the raw-bytes `EntryId.of`/`TrajectoryId.of`/
`MissionId.of` factories in favour of `.parse` on an already-hashed
hex string, plus `TrajectoryId.startedBy`/`MissionId.startedBy` from
an `EntryId`. `is_docking_station_api` 0.18.0 adds a
`CallSettingsChosenRead` case to `readForTrajectoryFollowers` and a
required `logbookId` parameter.

Not a drop-in release: a prior version's logbook can't be read by
this one and vice versa, given the wire-shape moves above — hence
the minor bump rather than a patch.

## 0.9.1

Locks `is_sign_in_vocabulary` and `is_web_address_vocabulary` to
0.1.3, within their existing ranges (the latter's floor moves to
`^0.1.3`) — a lock-only re-release for the rules-table batch window,
whose preflight refused the six tags on two patch splits. 0.1.3 of
`is_web_address_vocabulary` stops its decoders copying a refused
value into an error message, where a signed URL's token could reach
a log. Nothing else changes.

## 0.9.0

Migrates to live rules: `is_flight_rules` ^0.15.0 (breaking) and
`is_airlock_api` ^0.28.0. `RulesVersion` is now held as live mutable
state in `GrantsReaches`, kept current by a `noteRulesVersion`
callback as each `rules-version` entry arrives, rather than one fixed
table read at startup. `is_docking_station_api` bumps to ^0.15.0 and
`is_conversation_vocabulary` to ^0.3.0 (its reply-endpoint split).
`CallsTheModel` ships with `newestAllowedChoice` always `null` —
correct until a module starts writing a settings choice (task 128).

Subscribes to the logbook by name (`kindsTheAirlockReads`), not `*`,
ahead of the logbook's own read-grant-by-kind enforcement. An allowed
`Reads`/`Writes` is now denied outright at `decide()` time instead of
granted unconditionally, fixing a live hang (there is no file driver
on this machine yet). Adds a CI workflow running analyze, test and a
publish dry run.

`is_teams_module` moves from a git dependency to `^0.0.27` on pub.dev
(same code as the git ref it replaces), clearing the publish dry
run's only failure. Stops hashing `EntryId.of(recorded)` for a
proposal's wire identity, reading `EntryId.parse(id.hex)` off the
logbook's own `Entry.id` instead — `is_shapes` is removing
`EntryId.of`.

## 0.8.0

Locks `checked_json` to 0.4.2 (0.4.0 overran the stack on deeply
nested JSON; 0.4.1 fixed `JsonObject.decode`/`parse` but left
`decodeJsonRefusingDuplicateKeysAndUnsafeIntegers` unguarded, which
0.4.2 closes) — within the existing `^0.4.0` constraint.

`runAirlockService` takes `driversFor(Suit)` in place of one fixed
`Drivers`, so each trajectory's drivers come from its own suit rather
than every trajectory sharing the same set. New `ProgramDriversBySuit`
resolves and caches a program driver per suit, checking its identity
against that suit's own OS user (each suit's `program-open@`/
`program-contained@` process runs as the suit itself) — fixes
`teams-reply-drawing` and every other program-dispatched action
always ending `NothingRan`, since every trajectory previously got
`programs: null`. New env vars: `AIRLOCK_PROGRAM_DRIVER_SOCKET_DIR`
(required) and `AIRLOCK_PROGRAM_DRIVER_RELEASE` (optional, same shape
as `AIRLOCK_WEB_DRIVER_RELEASE`). `files` stays `null` for every suit —
task 100's file-grant design isn't ready.

## 0.7.0

Drops `is_effects` entirely, following its dissolution into
`is_outcome_vocabulary`, `is_relative_path_vocabulary`,
`is_file_request_vocabulary`, `is_program_request_vocabulary` and
`is_web_request_vocabulary`. `CarriesOutActions` is gone: `Trajectory`
now takes a `Drivers` record (`files`, `programs`, `web`, `model`)
naming each driver's slot, so two drivers of the same kind can no
longer both be given. `Underway`'s `Progress` becomes the sealed
`DriverProgress` (`ProgramPrinted`/`ModelReplyArriving`), since the
program driver and model driver report different piece types.

`is_airlock_api` bumps to ^0.26.0 (renames its `ModelCall` to
`ModelCallNamingRequestEntry`, dodging the clash with
`is_model_vocabulary`'s own `ModelCall`), `is_flight_rules` to
^0.12.0, `is_model_vocabulary` to ^0.5.0, `is_sign_in_vocabulary` to
^0.1.2, and `is_web_request_vocabulary` to ^0.1.1 (`ProposedRequest`
now throws `ArgumentError` on two header names that fold to the same
one; this repo's own `avoid_catching_errors`/
`avoid_catches_without_on_clauses` rules forbid catching it, so the
existing driver-threw path in `Trajectory._consider` — write
`StoppedPartway`, then rethrow — handles it instead of a caught
refusal).

## 0.6.0

`Trajectory`, `DecidesActionsAndWritesToTheLogbook` and `Underway` move
here from `is_airlock_api` (0.21.0/0.22.0, "the contract holds types and
their JSON only"): deciding and carrying an action out, over this
package's own drivers, was never the contract's job. `is_airlock_api`
keeps `CarriesOutEachProgram`, the interface `Trajectory` now implements
one dispatcher of per decided action — bumped to ^0.22.0, with
`is_effects` ^0.17.0, `is_flight_rules` ^0.9.0. Every type `is_effects`
no longer re-exports (`ModelReply`, `SignIn`, `Origin`/`WebPath`/
`PathPrefix`/`AddressPrefix`) is now a direct dependency on its own
vocabulary package.

The reply arm: `runAirlockService` and `Trajectory` take `slackReplies`
and `webAddressReplies` writers (`is_reply_requests_api` ^0.2.0); a
`RepliesToOwnConversation` reach is granted through
`WhatMayLeaveThisMachine.signInForReply`, to the trajectory's own
`ReplyEndpoint` (`is_conversation_reply_vocabulary` ^0.1.0, no longer
narrowed to a web address before `GrantsReaches` sees it). Teams is
wired into `bin/airlock_service.dart` (`is_teams_module`, pinned to the
`teams_module` repo's `v0.0.14` tag — pure, no secrets, no new env
vars); Slack's writer waits on `is_slack_module` publishing.

## 0.2.1

- `AIRLOCK_MODEL_DRIVER_SOCKETS`'s JSON map now carries each sign-in's
  model driver as `{"socket": ..., "user": ...}` in one entry, rather
  than a bare socket path. `RoutesModelCallsBySignIn` checks each
  driver's `user` the same way `AIRLOCK_WEB_DRIVER_USER` already
  checks the web driver — against the kernel's own report of who
  connects, never derived from the socket file. Fixes a regression
  0.2.0 shipped with: the live `61e8d64` unit already checked its one
  model driver's user, and moving to routing-by-sign-in (0.2.0) dropped
  that check entirely, with nothing replacing it (Nick's ruling, 22
  Nov: a release must not check less than what is already live).

## 0.2.0

First tagged release — the version catches up to everything shipped
since the live deploy at `61e8d64`, so infra has a tag to deploy
against. Every environment variable change below is what distinguishes
a deploy of this tag from the live `61e8d64` unit.

- Driver release identity: `bin/airlock_service.dart` now requires
  `AIRLOCK_WEB_DRIVER_USER` (the web driver's own process user, by name
  or numeric uid), checked against the kernel's own report of who
  connects (`is_unix_socket_user_check`), not derived from the socket
  file. `AIRLOCK_WEB_DRIVER_RELEASE` is new and optional: an exact
  `<sha>-<digest>` release id the web driver's socket is expected to be
  running; unset means no release is checked, only its user.
- Route model calls by sign-in: `AIRLOCK_MODEL_DRIVER_SOCKET` (one
  socket) is replaced by `AIRLOCK_MODEL_DRIVER_SOCKETS` (a JSON map
  file's path, sign-in name -> that sign-in's model driver's socket —
  the shape 0.2.1 corrects, see above). `RoutesModelCallsBySignIn`
  dispatches each call to whichever driver its sign-in names, refusing
  a sign-in the map holds none for.
- `RecordedAirlock` renamed to `Airlock`; `record` vocabulary renamed to
  `logbook`/`entry` throughout, matching `is_airlock_api`'s own move.
  `AIRLOCK_RECORD_SOCKET`/`AIRLOCK_RECORD_READ_SOCKET` are renamed to
  `AIRLOCK_LOGBOOK_SOCKET`/`AIRLOCK_LOGBOOK_READ_SOCKET`; the old names
  are still accepted as a fallback until infra's migration window has
  run.

## 0.1.0

- Start `is_airlock`: `RecordedAirlock<R>`, an `Airlock<R>` whose record is an
  `is_journal` journal, and `witness`, which records an arrival exactly as
  it came, before anything reads it. Nick later ruled that witnessing is
  entirely this package's job — `is_airlock_api` will define no `Witnessed`
  type at all, for arrivals or prompts.
- Re-export `is_airlock_api` and `is_effects`: writing `decide` means naming
  `Decision`, `Allow`, `Deny` and `DecidedBy` at least, so a caller of
  `RecordedAirlock` needs them whether or not it depends on those packages
  itself. Without the re-export, a caller would have to repeat this
  package's git pins on both to name them, with the two able to drift
  apart.
- `Witness`, holding `witness` and `prompt`, factored out from
  `RecordedAirlock` (which now extends it): needs no rules and decides no
  runs, so a caller with neither — a pipeline sending its own prompts —
  builds one directly instead of inventing a `decide`/`narrows` it
  doesn't have.
- `Witness.prompt`: sends a prompt, records it (masked) before anything
  goes, gathers the reply as it arrives, records that too, and returns
  the reply's own id alongside exactly what it recorded. Replaces an
  earlier `prompting`/`PromptTap`/`ReplyTap` design where a caller drove
  its own HTTP and the airlock only recorded what it was handed — Nick
  ruled that out: the airlock is the only thing that sends, so no caller
  can hold a client of its own. The record format (`model prompt`/`model
  reply`, the link, per-provider `source`, `JourneyPathId` `pass`) is
  unchanged; only who holds the connection moved.
- `prompt` strips the default `Accept-Encoding` it would otherwise send
  and turns `autoUncompress` off on a client it makes for itself, so the
  bytes recorded and returned match the bytes that actually crossed the
  wire — compression only happens when the caller's own headers ask for
  it. Without this, an upstream that compressed its reply would be
  recorded decompressed while its headers still said `gzip`.
- `RecordedAirlock<R, P>`: follows `is_airlock_api` 0.2.0's move to
  `Airlock<R, P>`, where `P` is the host's place-in-a-turn type and every
  `Entry<P>` carries one. `decide`/`narrows` are unaffected; `record` takes
  `Entry<P>`, and the journal line for each entry now names its place.
  Superseded a few commits later by `Entry<R, P>` — see below.
- Fix `is_effects`'s pubspec comment: at the time, it had never been
  published to pub.dev at all (not merely an outdated 0.1.0), so the
  hosted entry plus `dependency_overrides` pairing was structural, not
  optional. `is_effects` has since published 0.1.0 for real; the
  override is gone and this is a plain hosted dependency now.
- `bin/airlock_service.dart`: runs `witness` as its own process over a
  Unix socket, for a host (the Teams relay) that can't hold a journal
  itself without losing `dart compile exe`. One request, one response,
  one connection; never a success on a failure. `SIGTERM`/`SIGINT` stop
  new connections, wait for in-flight ones, then close the journal —
  never the other way around.
- Bump `is_journal` to 0.3.0 — hosted; briefly git-pinned because
  pub.dev's package listing lags a fresh publish by about ten minutes,
  which read as "not published" until it caught up — which can run
  compiled given its code hash at build time. `WitnessService` answers an
  `ObjectNotKept` failure (the entry went in, its object did not)
  distinctly — `{"error": ..., "entry": ...}` — so a client knows not to
  retry the same request, which would record the arrival twice.
- Follow `is_airlock_api` 0.2.0's move to `Entry<R, P>` (every kind now
  carries both the rules type and the place type, not just `P`) and
  `PathInRepo` → `RelativePath` (now `is_effects`'s own, published).
  `record` takes `Entry<R, P>`; the journal line's switch over `Entry`
  is exhaustive again, with no throwing fallback case — the earlier
  `Entry<P>` shape couldn't bind `Narrowed`'s independent `R`, so Dart
  could never prove the switch covered every kind.
- `Reach` gains a fourth case, `Sends(origin, signIn)` — posting to a
  chat, an issue tracker or any site out of the home, decided like any
  other effect. The journal line now covers it: `sends <origin> as
  <sign-in>` (or `as no sign-in`).
- Bump `is_journal` again, to 0.4.0: its code hash now covers
  `is_content_id`'s resolved source too, not just `is_journal`'s own, so
  every build's hash changed from 0.3.0's. Verified end to end again —
  compiled, ran, witnessed a real request, `SIGTERM`'d, exited clean —
  with the resulting `-Dis_journal.code=...` matching journal-0f's
  quoted hash exactly.
- `PromptRecord.headers` is `MaskedHeaders`, not a bare `Map<String,
  String>`: the only way to make one is `MaskedHeaders.of`, which calls
  `masked` itself, so a `PromptRecord` can hold a credential only by a
  caller bypassing the type altogether, not by forgetting to mask first.
  Added the stronger test `claude_call_test.dart` already had in
  `intelligent-reporting`'s pipeline: the real credential sent on the
  wire never appears anywhere in the journal's stored bytes, scanned
  directly, not just the one field a decoder happens to read back.
- Remove `Witness.prompt` and everything built for it (`PromptRecord`,
  `ReplyRecord`, `PromptId`, `ReplyEnd`/`ReplyComplete`/`ReplyCancelled`/
  `ReplyFailed`, `MaskedHeaders`, `masked`) — all of the above six entries
  describe work this package no longer does. Nick's reshape of 14 Nov:
  the conversation does not go through the airlock at all. The agent
  loop writes each turn to the journal itself, and a model call's bytes
  are recorded by whatever sends them (`claude -p`'s proxy, in
  `agent_loop`), not by `is_airlock`. `Witness` keeps only `witness`;
  `RecordedAirlock` no longer takes an `HttpClient`, since nothing here
  sends anything. Kept out of `is_airlock`'s own history is fine —
  `git log` before 14 Nov 2026 has the design if it's needed again,
  wherever it actually ends up living.
- `is_airlock` no longer holds a journal of its own at all (Nick's
  ruling, 15 Nov): `is_journal` 0.5.0's one writer service is the
  record's one writer, for every sender, and `is_airlock` is one of its
  senders. `Witness`/`RecordedAirlock` take a `RecordClient` (new),
  which sends `<kind>\n-\n<body>` over a Unix socket (the writer's own
  wire protocol) and returns an `EntryHash`, or throws `RecordRefused`
  (nothing added, safe to retry once fixed) or `RecordFailed` (the
  entry's in, its object may not be — don't retry). `follows` is always
  `-`: every entry this package sends starts its own chain; only the
  agent loop appends to a journey path's own.
- `bin/airlock_service.dart` is a pure sender now: no `Journal.open`,
  no compiled-build code hash — that's the writer service's build
  concern entirely. Takes `AIRLOCK_RECORD_SOCKET` (the writer's socket)
  alongside the existing `AIRLOCK_SOCKET_PATH`/`AIRLOCK_SOCKET_MODE`.
- Tests spin up a real `dart run is_journal:service` subprocess
  (`test/journal_service_harness.dart`) rather than reimplementing or
  mocking the writer's protocol — matching this org's preference for
  testing against the real thing throughout. Verified the whole chain
  by hand too: a real writer service, a real `bin/airlock_service.dart`,
  a real relay-shaped request, the entry landing in the journal with
  the right wire header and body, both processes exiting clean on
  `SIGTERM`.
