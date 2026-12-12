import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_airlock/is_airlock.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show
        BodyFieldName,
        encodeReplyEndpoint,
        PinnedBodyFields,
        RepliesUnderWebAddress,
        RepliesWithPinnedBodyFields,
        ReplyEndpoint;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart'
    show
        DecisionBody,
        DenyHead,
        Kind,
        RefusalWithoutDetail,
        RefusedWithoutDetail;
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart'
    show UserId;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart'
    show AddressPrefix, Origin, PathPrefix, WebPath;
import 'package:test/test.dart';

import 'fake_ids.dart';
import 'logbook_service_harness.dart';

/// Every [skippedMalformedEntryKind] line in [harness]'s logbook so far,
/// the same `<kind>\n<previous>\n<body>` reading [_awaitAnswer] uses for
/// [outcomeOfProposedActionKind].
List<String> _skippedEntryLines(Directory journalDir) => [
  for (final bytes in _entries(journalDir))
    utf8.decode(bytes, allowMalformed: true),
].where((text) => text.startsWith('$skippedMalformedEntryKind\n')).toList();

/// Builds one [Entry] exactly as [runAirlockService] reads it off a real
/// subscription, without going through [LogbookWriter]: the writer's own
/// schema checks refuse a malformed `event-admitted-to-mission` or
/// `users-assigned-to-trajectory` body before it is ever in the logbook (task
/// 38's own testing hit this), so a *historical* malformed entry — one
/// task 38 exists for — can only be exercised by handing
/// [runAirlockService] a fabricated [Entry] directly, the same shape a
/// pre-validation writer, or a bug in validation, could have left behind.
Entry _fakeEntry(
  String kind,
  ObjectId? previous,
  Uint8List body, {
  TrajectoryId? trajectory,
}) {
  final recorded = Uint8List.fromList([
    ...utf8.encode('$kind\n${previous?.hex ?? '-'}\n'),
    ...body,
  ]);
  return Entry(
    id: ObjectId.of(recorded),
    kind: Kind.parse(kind)!,
    previous: previous,
    trajectory: trajectory,
    recorded: recorded,
  );
}

/// Stores [entry] in the logbook through [writer], so the logbook holds
/// the very bytes a test then hands [runAirlockService] in an order of
/// its own choosing: the logbook accepts a decision only on an entry it
/// stores.
Future<void> _store(LogbookWriter writer, Entry entry) async {
  final recorded = entry.recorded;
  final bodyStart = recorded.indexOf(0x0A, recorded.indexOf(0x0A) + 1) + 1;
  _written(
    await writer.write(
      entry.kind,
      Uint8List.sublistView(recorded, bodyStart),
      previous: entry.previous,
    ),
  );
}

/// One `rules-version` [Entry], as the operator writes it before the
/// docking station ever admits anything: a [TrajectoryStarts] read before
/// any rules-version entry is unreadable (is_docking_station_api 0.15.0's
/// own doc on `readForTrajectoryFollowers`).
Entry _fakeRulesVersionEntry() => _fakeEntry(
  'rules-version',
  null,
  Uint8List.fromList(utf8.encode(jsonEncode(_rulesVersionJson))),
);

/// The bytes of every entry the harness's logbook holds, in order — the
/// same reading [airlock_test.dart] uses, duplicated here rather
/// than shared since each test file's `main` owns its own fixtures.
List<Uint8List> _entries(Directory journalDir) {
  final bytes = File('${journalDir.path}/entries').readAsBytesSync();
  return [
    for (var i = 0; i + 96 <= bytes.length; i += 96)
      _object(journalDir, Uint8List.sublistView(bytes, i + 64, i + 96)),
  ];
}

Uint8List _object(Directory journalDir, Uint8List digest) {
  final id = ObjectId.fromDigest(digest)!;
  final file = File(
    '${journalDir.path}/objects/${id.hex.substring(0, 2)}/${id.hex.substring(2)}',
  );
  return file.readAsBytesSync();
}

/// [write]'s id, or fails the test with its refusal. [AlreadyRecorded]
/// counts as written, same as [LogbookClient.send] treats it.
ObjectId _written(WriteResult result) => switch (result) {
  Written(:final entry) || AlreadyRecorded(:final entry) => entry,
  WriteRefused(:final why) => throw StateError('refused: $why'),
  _ => throw StateError('not written: $result'),
};

/// This process's own real uid — the one the logbook service's socket
/// actually sees from a write this process makes, whatever `uidOf` says.
final _realUid = int.parse(
  Process.runSync('id', ['-u']).stdout.toString().trim(),
);

/// The live rules table every test here starts from unless it overrides
/// `rulesVersion` on [_admitAndAssign]/[_propose]/[_proposeReadAtRealPlace]:
/// grants nothing.
final _rulesVersionJson = {
  'format': 'v1',
  'startingModel': {'signIn': 'nick-claude-team', 'model': 'claude-opus-5-5'},
  'people': <String, Object?>{},
  'rules': <Object?>[],
};

/// The account [_callSettingsChooser] names, under the person
/// [_callSettingsPerson] on a `rules-version`'s own people list — the
/// chooser every call-settings-chosen test here uses.
const _callSettingsChooser = 'teams:nick-account';
const _callSettingsPerson = 'nick';

/// A `rules-version` whose table has one [MayChooseCallSettings] row,
/// named [row], letting [_callSettingsPerson] (`who: anyone` when
/// [anyone] is true) choose any sign-in/model/effort anywhere — what
/// [_fakeCallSettingsChosenBody]'s own settings are judged against to
/// produce a [ChoiceAllowed].
Map<String, Object?> _rulesVersionWithChooseCallSettingsRow({
  String row = 'nick-may-choose',
  bool anyone = false,
}) => {
  'format': 'v1',
  'startingModel': {'signIn': 'nick-claude-team', 'model': 'claude-opus-5-5'},
  'people': <String, Object?>{
    _callSettingsPerson: [_callSettingsChooser],
  },
  'rules': [
    {
      'name': row,
      'who': anyone ? 'anyone' : {'person': _callSettingsPerson},
      'where': 'anywhere',
      'allows': {
        'kind': 'chooseCallSettings',
        'signIn': 'nick-claude-team',
        'models': 'any',
        'effort': 'any',
      },
    },
  ],
};

/// A `rules-version` whose people list names [_callSettingsPerson], but
/// whose table has no row at all — [ChoiceAllowed] can never be reached
/// for them, only [NoRowCoversChoice].
final _rulesVersionWithPersonButNoRow = {
  'format': 'v1',
  'startingModel': {'signIn': 'nick-claude-team', 'model': 'claude-opus-5-5'},
  'people': <String, Object?>{
    _callSettingsPerson: [_callSettingsChooser],
  },
  'rules': <Object?>[],
};

/// One `call-settings-chosen` entry's own body: [chooser] chose
/// `nick-claude-team`/`claude-opus-5-5` at `medium`, in the relayed entry
/// named [event] (`ObjectId.of(utf8.encode(seed)).hex` for whichever seed
/// [_admitAndAssign] admitted the trajectory under).
Map<String, Object?> _fakeCallSettingsChosenBody({
  required String event,
  String chooser = _callSettingsChooser,
}) => {
  'choiceFormat': 1,
  'event': event,
  'chooser': chooser,
  'settings': {
    'signIn': 'nick-claude-team',
    'model': 'claude-opus-5-5',
    'effort': 'medium',
  },
  'how': 'chosenInDialog',
};

/// A trajectory's makeup, fixed at admission: no programs, no tools —
/// nothing in this file's tests reaches [TrajectoryMakeup.allowsProgram].
final _makeupJson = {
  'programsNetwork': 'noNetworkOfTheirOwn',
  'programsItMayRun': <String>[],
  'programsItNeeds': <String>[],
  'givenTools': <Object?>[],
};

/// Writes docking_station's admitted entry and loop_launcher's assigned
/// entry through [writer], under [makeup] (`_makeupJson`'s shape by
/// default) and [rulesVersion] (`_rulesVersionJson`'s shape by default,
/// granting nothing) — the rules-version entry is written first, as the
/// operator's own always are. Returns the trajectory's id and the assigned
/// entry's hash — the chain's tip so far, for whatever is written on it
/// next.
Future<(TrajectoryId, ObjectId)> _admitAndAssign(
  LogbookWriter writer, {
  Map<String, Object?>? makeup,
  Map<String, Object?>? rulesVersion,
  String suit = 'suit-1',
  String seed = 'fake event',
}) async {
  await writer.write(
    Kind.parse('rules-version')!,
    Uint8List.fromList(
      utf8.encode(jsonEncode(rulesVersion ?? _rulesVersionJson)),
    ),
  );

  const admittedKind = 'event-admitted-to-mission';
  final admittedBody = Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'decisionFormat': 2,
        'event': ObjectId.of(utf8.encode(seed)).hex,
        'by': 'rules',
        'translatedEvent': {
          'case': 'message-said',
          'addressInExternalSystem':
              'fake:address-${seed.replaceAll(' ', '-')}',
        },
        'startsMission': true,
        'startsTrajectory': true,
        'trajectoryMakeup': makeup ?? _makeupJson,
        'startsTurn': true,
      }),
    ),
  );
  final admittedObject = Uint8List.fromList([
    ...utf8.encode('$admittedKind\n-\n'),
    ...admittedBody,
  ]);
  final trajectoryId = fakeTrajectoryId(admittedObject);
  await writer.write(Kind.parse(admittedKind)!, admittedBody);

  final assignedHash = _written(
    await writer.write(
      Kind.parse('users-assigned-to-trajectory')!,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'trajectory': trajectoryId.hex,
            'mission': fakeMissionId(admittedObject).hex,
            'loopUser': 'loop-1',
            'suit': suit,
          }),
        ),
      ),
    ),
  );
  return (trajectoryId, assignedHash);
}

/// Writes an admitted+assigned trajectory, then an agent loop's proposed
/// read on its chain, through [writer] — exactly the three entries
/// [runAirlockService] needs to decide something. Returns the proposed
/// entry's own [EntryId] (`Trajectory.consider`'s and
/// [readOutcomeOfProposedAction]'s `proposed` space — `EntryId.of` its
/// object bytes, header included: the same sha256 `write()`'s own
/// [ObjectId] is, under is_airlock_api's own type).
Future<EntryId> _propose(
  LogbookWriter writer, {
  Map<String, Object?>? makeup,
  Map<String, Object?>? rulesVersion,
  String suit = 'suit-1',
}) async {
  final (_, assignedHash) = await _admitAndAssign(
    writer,
    makeup: makeup,
    rulesVersion: rulesVersion,
    suit: suit,
  );

  final proposedBody = Uint8List.fromList(
    utf8.encode(jsonEncode({'program': 'read', 'place': 1, 'input': ''})),
  );
  await writer.write(
    Kind.parse(ActionProposedByAgentLoop.kind)!,
    proposedBody,
    previous: assignedHash,
  );
  return fakeEntryId(
    Uint8List.fromList([
      ...utf8.encode(
        '${ActionProposedByAgentLoop.kind}\n${assignedHash.hex}\n',
      ),
      ...proposedBody,
    ]),
  );
}

/// [proposedId]'s answer, if any of [harness]'s entries already carry one;
/// waits up to [timeout] (polling every 20ms), rather than for a listener
/// end `runAirlockService` never reaches.
Future<({EntryId proposed, Object? result})?> _awaitAnswer(
  LogbookServiceHarness harness,
  EntryId proposedId, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    for (final bytes in _entries(harness.journalDir)) {
      final text = utf8.decode(bytes, allowMalformed: true);
      if (!text.startsWith('$outcomeOfProposedActionKind\n')) continue;
      final body = text.substring(
        text.indexOf('\n', outcomeOfProposedActionKind.length + 1) + 1,
      );
      final decoded = readOutcomeOfProposedAction(body);
      if (decoded != null && decoded.proposed.hex == proposedId.hex) {
        return decoded;
      }
    }
  }
  return null;
}

/// Writes a `file-driver-serving` entry naming [suit] and [run]
/// (systemd's own `$INVOCATION_ID`, opaque here — a distinct one per
/// call unless given, so two calls are never byte-identical and
/// deduped to the one entry), as the file driver would on start:
/// without one, nothing in [runAirlockService] ever grants a file
/// action, same as no driver running at all. Returns the [run] used,
/// for a later `file-driver-stopped` naming the same one.
Future<String> _serving(
  LogbookWriter writer, {
  String suit = 'suit-1',
  String? run,
}) async {
  final theRun = run ?? _uniqueRun();
  await writer.write(
    Kind.parse('file-driver-serving')!,
    Uint8List.fromList(utf8.encode(jsonEncode({'suit': suit, 'run': theRun}))),
  );
  return theRun;
}

/// A `run` value distinct from every other this test file has made,
/// standing in for systemd's own random `$INVOCATION_ID`.
int _runCounter = 0;
String _uniqueRun() => 'run-${_runCounter++}';

/// Like [_propose], but for program `read` at a real [PlaceInTrajectory]
/// place (`[0, 0, n]`), so the proposal is actually decided through
/// [Trajectory._consider] rather than rejected for an unparseable place —
/// task 100's own grant path needs that to be exercised.
Future<EntryId> _proposeReadAtRealPlace(
  LogbookWriter writer,
  int n, {
  Map<String, Object?>? makeup,
  Map<String, Object?>? rulesVersion,
  String suit = 'suit-1',
  String seed = 'fake event',
}) async {
  final (_, assignedHash) = await _admitAndAssign(
    writer,
    makeup: makeup,
    rulesVersion: rulesVersion,
    suit: suit,
    seed: seed,
  );
  final proposedBody = Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'program': 'read',
        'place': [0, 0, n],
        'input': 'a.txt',
      }),
    ),
  );
  await writer.write(
    Kind.parse(ActionProposedByAgentLoop.kind)!,
    proposedBody,
    previous: assignedHash,
  );
  return fakeEntryId(
    Uint8List.fromList([
      ...utf8.encode(
        '${ActionProposedByAgentLoop.kind}\n${assignedHash.hex}\n',
      ),
      ...proposedBody,
    ]),
  );
}

/// Every [fileRequestGrantedKind] entry in [harness]'s logbook so far.
List<String> _grantLines(Directory journalDir) => [
  for (final bytes in _entries(journalDir))
    utf8.decode(bytes, allowMalformed: true),
].where((text) => text.startsWith('$fileRequestGrantedKind\n')).toList();

/// Every [kind] entry's own body, decoded, in [journalDir] so far — the
/// same `<kind>\n<previous>\n<body>` reading [_grantLines] uses, for a kind
/// whose body is a JSON object rather than a line of text.
List<JsonObject> _entriesOfKind(Directory journalDir, String kind) =>
    [
      for (final bytes in _entries(journalDir))
        utf8.decode(bytes, allowMalformed: true),
    ].where((text) => text.startsWith('$kind\n')).map((text) {
      final start = text.indexOf('{');
      return JsonObject.decode(text.substring(start));
    }).toList();

/// Polls [read] every 20ms until it answers non-null, or fails the test
/// after [timeout]: for a value a closure captures as a side effect of
/// [runAirlockService] reading a fake entry, with no logbook write of its
/// own to poll for (same shape as [_awaitAnswer], for values outside the
/// logbook).
Future<T> _awaitValue<T extends Object>(
  T? Function() read, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    final value = read();
    if (value != null) return value;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('value never arrived within $timeout');
}

/// Writes one [ModelRequestPiece] of [text] on the trajectory's own chain,
/// extending [previous], and returns its own [EntryId].
Future<EntryId> _writeModelRequestPiece(
  LogbookWriter writer,
  String text, {
  required ObjectId previous,
}) async {
  final body = Uint8List.fromList(
    utf8.encode(jsonEncode(ModelRequestPiece(text).toJson())),
  );
  await writer.write(
    Kind.parse(ModelRequestPiece.kind)!,
    body,
    previous: previous,
  );
  return fakeEntryId(
    Uint8List.fromList([
      ...utf8.encode('${ModelRequestPiece.kind}\n${previous.hex}\n'),
      ...body,
    ]),
  );
}

/// Admits and assigns a trajectory, writes one [ModelRequestPiece] of
/// [text] (used as both the system prompt and the request, joining to its
/// own sha256), writes the [ModelRequestFromPieces] naming it, then
/// proposes `AskTheModel` naming that entry — exactly the chain
/// [runAirlockService] needs to read `model-request` and
/// `model-request-piece` back off the subscription it asked for (the
/// regression these two kinds being missing from `kindsTheAirlockReads`
/// caused: `entryOn` always answered "not in the logbook" and every
/// model call failed).
Future<EntryId> _proposeModelCall(
  LogbookWriter writer,
  String text, {
  Map<String, Object?>? makeup,
  Map<String, Object?>? rulesVersion,
  String suit = 'suit-1',
}) async {
  final (_, assignedHash) = await _admitAndAssign(
    writer,
    makeup: makeup,
    rulesVersion: rulesVersion,
    suit: suit,
  );
  final pieceId = await _writeModelRequestPiece(
    writer,
    text,
    previous: assignedHash,
  );
  final pieceObjectId = ObjectId.parse(pieceId.hex)!;
  final textFromPieces = {
    'pieces': [pieceId.hex],
    'sha256': ObjectId.of(utf8.encode(text)).hex,
  };
  final requestBody = Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'systemPrompt': textFromPieces,
        'request': textFromPieces,
        'builtFrom': <String>[],
      }),
    ),
  );
  await writer.write(
    Kind.parse(ModelRequestFromPieces.kind)!,
    requestBody,
    previous: pieceObjectId,
  );
  final requestId = fakeEntryId(
    Uint8List.fromList([
      ...utf8.encode('${ModelRequestFromPieces.kind}\n${pieceObjectId.hex}\n'),
      ...requestBody,
    ]),
  );
  final proposedBody = Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'program': 'model',
        'place': [0, 0, 0],
        'input': {'request': requestId.hex},
      }),
    ),
  );
  final requestObjectId = ObjectId.parse(requestId.hex)!;
  await writer.write(
    Kind.parse(ActionProposedByAgentLoop.kind)!,
    proposedBody,
    previous: requestObjectId,
  );
  return fakeEntryId(
    Uint8List.fromList([
      ...utf8.encode(
        '${ActionProposedByAgentLoop.kind}\n${requestObjectId.hex}\n',
      ),
      ...proposedBody,
    ]),
  );
}

/// An [AsksTheModel] that hands [onAsked] the joined system prompt and
/// request it was given, then answers a canned [FinishedReply].
final class _FakeAsksTheModel implements AsksTheModel {
  _FakeAsksTheModel(this.onAsked);

  final void Function(String systemPrompt, String request) onAsked;

  @override
  Future<Outcome<ModelReply>> askTheModel(
    ModelSignInName signIn,
    ModelName model,
    String systemPrompt,
    String request, {
    required void Function(ReplyArriving piece) report,
  }) async {
    onAsked(systemPrompt, request);
    return const Ran(FinishedReply(text: 'ok'));
  }
}

/// The ruling for every reach no test here proposes: these tests propose
/// only reads and model calls.
const _notProposedHere = Refuse(RefusedByRules('no test here proposes this'));

ReadRuling _grantRead(Reads _) => const GrantRead(by: null);
ModelCallRuling _refuseModelCall(CallsTheModel _) => _notProposedHere;
ModelDriver? _noModelDriver(ModelSignInName _) => null;
Drivers _noDrivers(Suit _) =>
    const (files: null, programs: null, web: null, model: null);
void _sayNothing(String _) {}

/// [runAirlockService] writing to [harness]'s logbook and, unless
/// [subscribe] says otherwise, reading the kinds production reads
/// ([kindsTheAirlockReads]): every read granted unless
/// [onRead] says otherwise, every model call refused unless [onModelCall]
/// says otherwise, and no drivers unless [driversFor] gives some. It drains
/// only when [drainOn] fires.
Future<void> _runService(
  LogbookServiceHarness harness, {
  Stream<Subscribed> Function()? subscribe,
  EntryIndex? entryIndex,
  ReadRuling Function(Reads reach) onRead = _grantRead,
  ModelCallRuling Function(CallsTheModel reach) onModelCall = _refuseModelCall,
  ModelDriver? Function(ModelSignInName signIn) modelDriverOf = _noModelDriver,
  Drivers Function(Suit suit) driversFor = _noDrivers,
  bool proposalsEnabled = true,
  void Function(String line) say = _sayNothing,
  Future<void> Function(AirlockRefusalOfUndecidedEntry refusal)? writeRefusal,
  void Function(
    TrajectoryId trajectory,
    TrajectoryAddress? at,
    TrajectoryMakeup makeup,
    EntryId admission,
    ReplyEndpoint? replyEndpoint,
  )?
  onTrajectoryStarted,
  void Function(TrajectoryId trajectory, CallChoiceDecision decision)?
  onCallSettingsChosen,
  void Function(RulesVersion? version)? onRulesVersion,
  Stream<void>? drainOn,
  SendsToTheLogbook? sends,
  Duration allowValidFor = const Duration(minutes: 5),
}) {
  final index = entryIndex ?? EntryIndex();
  final airlock = Airlock(
    sends ?? LogbookClient(harness.socketPath),
    entryOn: index.entryOn,
  );
  return runAirlockService(
    subscribe:
        subscribe ??
        () => LogbookReader(
          harness.readSocketPath!,
        ).subscribe(kinds: kindsTheAirlockReads),
    airlock: airlock,
    driversFor: driversFor,
    proposalsEnabled: proposalsEnabled,
    entryIndex: index,
    writeRefusal: writeRefusal ?? airlock.writeRefusal,
    writeLogbookEntry: airlock.writeLogbookEntry,
    writeOutcomeExtending: airlock.writeOutcomeExtending,
    writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
    writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
    say: say,
    onTrajectoryStarted: onTrajectoryStarted,
    onCallSettingsChosen: onCallSettingsChosen,
    onRulesVersion: onRulesVersion,
    modelDriverOf: modelDriverOf,
    onRead: (_, reach) => onRead(reach),
    onWrite: (_, _) => _notProposedHere,
    onStart: (_, _) => _notProposedHere,
    onWebRequests: (_, _) => _notProposedHere,
    onFetch: (_, _) => _notProposedHere,
    onModelCall: (_, reach) => onModelCall(reach),
    onReply: (_, _) => _notProposedHere,
    drainOn: drainOn ?? StreamController<void>().stream,
    allowValidFor: allowValidFor,
  );
}

/// One run of the service over the whole backlog: caught up, given a
/// moment to act on what it decided, then drained to a stop. Calling it
/// twice is a true restart, not two services racing, so a count taken in
/// [onRead] after the second call is of what that run did.
///
/// Count read rulings, not journal entries, to catch a re-decide: a deny
/// decided again has byte-identical bytes, which the logbook answers as
/// AlreadyRecorded rather than as a new entry.
Future<void> _runOnceAndDrain(
  LogbookServiceHarness harness, {
  required ReadRuling Function(Reads reach) onRead,
  bool proposalsEnabled = true,
}) async {
  final caughtUp = Completer<void>();
  final drain = StreamController<void>();
  final serviceDone = _runService(
    harness,
    onRead: onRead,
    proposalsEnabled: proposalsEnabled,
    say: (line) {
      if (line.contains('airlock service: live') && !caughtUp.isCompleted) {
        caughtUp.complete();
      }
    },
    drainOn: drain.stream,
  );
  await caughtUp.future.timeout(
    const Duration(seconds: 2),
    onTimeout: () => fail('service never reported caught up'),
  );
  // A moment for a (buggy) re-decide to land before draining.
  await Future<void>.delayed(const Duration(milliseconds: 200));
  drain.add(null);
  await drain.close();
  await serviceDone.timeout(
    const Duration(seconds: 2),
    onTimeout: () => fail('service did not drain to a stop'),
  );
}

/// Sends every entry but an outcome, where it stops as the process would
/// if it died between a decision and its outcome.
final class _StopsBeforeAnyOutcome implements SendsToTheLogbook {
  const _StopsBeforeAnyOutcome(this._logbook);

  final SendsToTheLogbook _logbook;

  @override
  Future<ObjectId> send(String kind, Uint8List body, {ObjectId? previous}) {
    if (kind == outcomeOfProposedActionKind) {
      throw StateError('stopped before writing the outcome');
    }
    return _logbook.send(kind, body, previous: previous);
  }
}

/// Sends every entry but an outcome, which it refuses as the sender table
/// would refuse every outcome from this user.
final class _RefusesOutcomes implements SendsToTheLogbook {
  const _RefusesOutcomes(this._logbook);

  final SendsToTheLogbook _logbook;

  @override
  Future<ObjectId> send(String kind, Uint8List body, {ObjectId? previous}) {
    if (kind == outcomeOfProposedActionKind) {
      throw const LogbookRefused(
        RefusedWithoutDetail(RefusalWithoutDetail.notOwner),
      );
    }
    return _logbook.send(kind, body, previous: previous);
  }
}

/// A [SendsToTheLogbook] that holds back every file grant until [release]
/// completes, as a grant retried through an outage lands late. [held]
/// completes when one is held.
final class _HoldsGrants implements SendsToTheLogbook {
  _HoldsGrants(this._logbook);

  final SendsToTheLogbook _logbook;
  final held = Completer<void>();
  final release = Completer<void>();

  @override
  Future<ObjectId> send(
    String kind,
    Uint8List body, {
    ObjectId? previous,
  }) async {
    if (kind == fileRequestGrantedKind) {
      if (!held.isCompleted) held.complete();
      await release.future;
    }
    return _logbook.send(kind, body, previous: previous);
  }
}

/// A `writeRefusal` that adds each refusal to [refusals] instead of
/// writing it: for entries a test hands the service without storing them,
/// since the logbook refuses any decision on an entry it never stored.
Future<void> Function(AirlockRefusalOfUndecidedEntry refusal) _recordInto(
  List<AirlockRefusalOfUndecidedEntry> refusals,
) =>
    (refusal) async => refusals.add(refusal);

void main() {
  late LogbookServiceHarness harness;

  setUp(() async {
    harness = await LogbookServiceHarness.start(
      [
        'rules-version',
        'event-admitted-to-mission',
        'users-assigned-to-trajectory',
        'action-proposed-by-agent-loop',
        'airlock-decision-on-action',
        'airlock-decision-on-web-request',
        'outcome-of-proposed-action',
        'skipped-malformed-entry',
        'trajectory-closed',
        fileRequestGrantedKind,
        'file-driver-serving',
        'file-driver-stopped',
        'file-request-taken',
        ModelRequestFromPieces.kind,
        ModelRequestPiece.kind,
        'call-settings-chosen',
        AirlockAllowedCallSettingsChoice.kind,
        AirlockRefusedCallSettingsChoice.kind,
      ],
      withReadSocket: true,
      // loop-1 must resolve to this test process's own real uid: the
      // logbook's chain-ownership check (`trajectory.loopUser != uid`)
      // compares the loopUser it wrote against the socket's real peer
      // uid, which nothing in this process can spoof — a made-up uid
      // for loop-1 would make every write past the assigned entry
      // 'not-owner'. suit-1 only needs to differ from it.
      uidOf: (user) => switch (user) {
        'loop-1' => UserId.parse(_realUid),
        'suit-1' => UserId.parse(_realUid + 1),
        'suit-2' => UserId.parse(_realUid + 2),
        _ => null,
      },
    );
  });

  tearDown(() async {
    await harness.stop();
  });

  test(
    'builds a trajectory from admitted+assigned and answers a proposed read',
    () async {
      final proposedId = await _proposeReadAtRealPlace(
        LogbookWriter(harness.socketPath),
        0,
      );

      unawaited(_runService(harness));

      final answer = await _awaitAnswer(harness, proposedId);
      expect(answer, isNotNull, reason: 'no answer within 2s');
      // Granted, then not carried out: no file driver is serving.
      final outcome = Program.read.outcomeFromJson(answer!.result);
      expect(outcome, isA<NothingRan>());
    },
  );

  test('an unreadable proposal on a stored trajectory is refused with an '
      'answer the logbook accepts', () async {
    final proposedId = await _propose(LogbookWriter(harness.socketPath));
    final said = <String>[];
    var ruled = 0;

    final serviceDone = _runService(
      harness,
      say: said.add,
      onRead: (_) {
        ruled++;
        return const GrantRead(by: null);
      },
    );

    final answer = await _awaitAnswer(harness, proposedId);
    expect(
      answer,
      isNotNull,
      reason: 'no answer within 2s; the service said: $said',
    );
    expect(Program.read.outcomeFromJson(answer!.result), isA<NothingRan>());
    expect(
      ruled,
      0,
      reason: 'refused as unreadable, never decided and answered for another '
          'reason',
    );
    expect(said, anyElement(contains('proposal unreadable')));
    // The service is still running: the refusal did not end it.
    var ended = false;
    unawaited(serviceDone.whenComplete(() => ended = true));
    await Future<void>.delayed(Duration.zero);
    expect(ended, isFalse);
  });

  test('an allowed read writes a file-request-granted entry, and rebuilding '
      "answered from it stops a restart deciding the same proposal twice "
      '(task 100)', () async {
    final writer = LogbookWriter(harness.socketPath);
    await _serving(writer);
    final proposedId = await _proposeReadAtRealPlace(writer, 0);
    var decided = 0;
    ReadRuling countAndGrant(Reads _) {
      decided++;
      return const GrantRead(by: null);
    }

    await _runOnceAndDrain(harness, onRead: countAndGrant);
    expect(decided, 1);
    final grants = _grantLines(harness.journalDir);
    expect(grants, hasLength(1));
    final body = JsonObject.decode(
      grants.single.substring(grants.single.indexOf('{')),
    );
    expect(body.string('proposed'), proposedId.hex);

    // A second run over the same backlog is a restart: answered must
    // already count this proposal's grant, or it is decided again. The
    // first run has fully drained before this one starts.
    await _runOnceAndDrain(harness, onRead: countAndGrant);
    expect(
      decided,
      1,
      reason:
          'answered must stop a restart from deciding the same '
          'proposal again',
    );
  });

  test('a restart after an allow was kept but before its outcome answers '
      'the proposal and never decides it again', () async {
    final proposedId = await _proposeReadAtRealPlace(
      LogbookWriter(harness.socketPath),
      0,
    );
    var decided = 0;
    ReadRuling countAndGrant(Reads _) {
      decided++;
      return const GrantRead(by: null);
    }

    await expectLater(
      _runService(
        harness,
        onRead: countAndGrant,
        sends: _StopsBeforeAnyOutcome(LogbookClient(harness.socketPath)),
      ),
      throwsA(isA<StateError>()),
    );
    expect(decided, 1);

    // The logbook keeps one decision per proposal, and an allow decided
    // again has a new valid-until, so a second decision would be refused.
    await _runOnceAndDrain(harness, onRead: countAndGrant);
    await _runOnceAndDrain(harness, onRead: countAndGrant);
    expect(decided, 1);
    final answer = await _awaitAnswer(harness, proposedId);
    expect(answer, isNotNull);
    expect(
      Program.read.outcomeFromJson(answer!.result),
      isA<StoppedPartway<Object?>>(),
      reason: 'whether an allow ran before the stop is unknown',
    );
  });

  test('an allow on a trajectory closed before it was written is answered by '
      'a deny with the reason, so the loop waiting on it is answered', () async {
    final writer = LogbookWriter(harness.socketPath);
    final (trajectory, assigned) = await _admitAndAssign(writer);
    final proposal = await writer.write(
      Kind.parse(ActionProposedByAgentLoop.kind)!,
      utf8.encode(
        jsonEncode({
          'program': 'read',
          'place': [0, 0, 0],
          'input': 'a.txt',
        }),
      ),
      previous: assigned,
    );
    final proposedId = switch (proposal) {
      Written(:final entry) => EntryId.parse(entry.hex)!,
      _ => fail('the proposal was not kept: $proposal'),
    };
    final closed = await writer.write(
      Kind.trajectoryClosed,
      utf8.encode(
        jsonEncode({
          'decisionFormat': 2,
          'by': 'person',
          'trajectory': trajectory.hex,
          'mission': trajectory.hex,
          'operator': 'nick',
          'reason': 'test',
        }),
      ),
    );
    expect(closed, isA<Written>());

    await _runOnceAndDrain(harness, onRead: _grantRead);

    final answer = await _awaitAnswer(harness, proposedId);
    expect(answer, isNotNull, reason: 'the loop must get an outcome');
    final outcome = Program.read.outcomeFromJson(answer!.result);
    expect(outcome, isA<NothingRan>());
    expect((outcome as NothingRan).why, contains('its trajectory closed'));
  });

  test('an outcome answers the proposal its chain extends, not the one its '
      'body names', () async {
    final writer = LogbookWriter(harness.socketPath);
    final answeredByChain = await _proposeReadAtRealPlace(writer, 0);
    final second = await writer.write(
      Kind.parse(ActionProposedByAgentLoop.kind)!,
      utf8.encode(
        jsonEncode({
          'program': 'read',
          'place': [0, 0, 1],
          'input': 'b.txt',
        }),
      ),
      previous: ObjectId.parse(answeredByChain.hex),
    );
    final namedInBody = switch (second) {
      Written(:final entry) => EntryId.parse(entry.hex)!,
      _ => fail('the second proposal was not kept: $second'),
    };
    final deny = await writer.write(
      Kind.parse(AirlockDecisionOnAction.kind)!,
      DecisionBody(
        ObjectId.parse(answeredByChain.hex)!,
        DenyHead.deny,
        Uint8List(0),
      ).encode(),
    );
    final denyEntry = switch (deny) {
      Written(:final entry) => entry,
      _ => fail('the deny was not kept: $deny'),
    };
    await writer.write(
      Kind.parse(outcomeOfProposedActionKind)!,
      utf8.encode(
        jsonEncode(
          outcomeOfProposedActionToJson(
            namedInBody,
            const NothingRan('names another proposal').toJson((_) => null),
          ),
        ),
      ),
      previous: denyEntry,
    );
    var decided = 0;
    ReadRuling countAndGrant(Reads _) {
      decided++;
      return const GrantRead(by: null);
    }

    await _runOnceAndDrain(harness, onRead: countAndGrant);

    expect(
      decided,
      1,
      reason:
          'the proposal the body named has no outcome on its own chain, '
          'so it is still decided',
    );
  });

  test('a file grant answers the proposal its chain extends, not the one its '
      'body names', () async {
    final writer = LogbookWriter(harness.socketPath);
    final grantedByChain = await _proposeReadAtRealPlace(writer, 0);
    final namedInBody = EntryId.parse(
      _written(
        await writer.write(
          Kind.parse(ActionProposedByAgentLoop.kind)!,
          utf8.encode(
            jsonEncode({
              'program': 'read',
              'place': [0, 0, 1],
              'input': 'b.txt',
            }),
          ),
          previous: ObjectId.parse(grantedByChain.hex),
        ),
      ).hex,
    )!;
    final decision = _written(
      await writer.write(
        Kind.parse(AirlockDecisionOnAction.kind)!,
        DecisionBody(
          ObjectId.parse(grantedByChain.hex)!,
          DenyHead.deny,
          Uint8List(0),
        ).encode(),
      ),
    );
    await writer.write(
      Kind.parse(fileRequestGrantedKind)!,
      utf8.encode(
        jsonEncode(
          fileRequestGrantedToJson(
            namedInBody,
            Suit.parse('suit-1')!,
            ReadFileRequest(RelativePath.parse('b.txt')!),
          ),
        ),
      ),
      previous: decision,
    );
    var decided = 0;
    ReadRuling countAndGrant(Reads _) {
      decided++;
      return const GrantRead(by: null);
    }

    await _runOnceAndDrain(harness, onRead: countAndGrant);

    expect(
      decided,
      1,
      reason:
          'the proposal the body named has no grant on its own chain, so '
          'it is still decided',
    );
  });

  test('a refusal of every outcome, met answering a proposal decided before '
      'a restart, stops the service instead of leaving the loop waiting '
      'quietly', () async {
    await _proposeReadAtRealPlace(LogbookWriter(harness.socketPath), 0);
    await expectLater(
      _runService(
        harness,
        sends: _StopsBeforeAnyOutcome(LogbookClient(harness.socketPath)),
      ),
      throwsA(isA<StateError>()),
    );

    await expectLater(
      _runService(
        harness,
        sends: _RefusesOutcomes(LogbookClient(harness.socketPath)),
      ).timeout(const Duration(seconds: 2)),
      throwsA(isA<LogbookRefused>()),
    );
  });

  test('a refusal of every outcome, met answering a grant whose driver '
      'stopped, stops the service with the grant still to answer', () async {
    final writer = LogbookWriter(harness.socketPath);
    final run = await _serving(writer);
    await _proposeReadAtRealPlace(writer, 0);
    await _runOnceAndDrain(harness, onRead: _grantRead);
    expect(_grantLines(harness.journalDir), hasLength(1));
    await writer.write(
      Kind.parse('file-driver-stopped')!,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({'suit': 'suit-1', 'run': run, 'result': 'exit-code'}),
        ),
      ),
    );

    await expectLater(
      _runService(
        harness,
        sends: _RefusesOutcomes(LogbookClient(harness.socketPath)),
      ).timeout(const Duration(seconds: 2)),
      throwsA(isA<LogbookRefused>()),
    );
  });

  test('a grant whose stop loses the tip to the driver\'s taken stays '
      'pending, and the taken, read with no run open, answers it', () async {
    final writer = LogbookWriter(harness.socketPath);
    final runA = await _serving(writer);
    final proposedId = await _proposeReadAtRealPlace(writer, 0);
    await _runOnceAndDrain(harness, onRead: _grantRead);
    final grant = _entries(harness.journalDir).firstWhere(
      (bytes) => utf8
          .decode(bytes, allowMalformed: true)
          .startsWith('$fileRequestGrantedKind\n'),
    );

    // The stop is logged before the take, so a restart replaying the stop
    // writes its NothingRan extending the grant and finds the take there.
    _written(
      await writer.write(
        Kind.parse('file-driver-stopped')!,
        Uint8List.fromList(
          utf8.encode(
            jsonEncode({'suit': 'suit-1', 'run': runA, 'result': 'exit-code'}),
          ),
        ),
      ),
    );
    _written(
      await writer.write(
        Kind.parse('file-request-taken')!,
        Uint8List.fromList(
          utf8.encode(jsonEncode({'proposed': proposedId.hex})),
        ),
        previous: ObjectId.of(grant),
      ),
    );

    final lines = <String>[];
    final caughtUp = Completer<void>();
    unawaited(
      _runService(
        harness,
        say: (line) {
          lines.add(line);
          if (line.contains('airlock service: live') && !caughtUp.isCompleted) {
            caughtUp.complete();
          }
        },
      ),
    );
    await caughtUp.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('service never reported caught up'),
    );
    expect(
      lines,
      contains(contains('another entry extends it first')),
      reason: 'the stop must have lost the tip to the taken',
    );

    final answer = await _awaitAnswer(harness, proposedId);
    expect(
      answer,
      isNotNull,
      reason:
          'the taken grant went unanswered: its stop dropped it, or the '
          'taken, read with no run open, did not answer it',
    );
    expect(
      Program.read.outcomeFromJson(answer!.result),
      isA<StoppedPartway<ReadResult>>(),
    );
  });

  test('a taken whose body can\'t be read still takes the grant its chain '
      'extends, so the grant is answered, not stuck', () async {
    final writer = LogbookWriter(harness.socketPath);
    final run = await _serving(writer);
    final proposedId = await _proposeReadAtRealPlace(writer, 0);
    await _runOnceAndDrain(harness, onRead: _grantRead);
    final grant = _entries(harness.journalDir).firstWhere(
      (bytes) => utf8
          .decode(bytes, allowMalformed: true)
          .startsWith('$fileRequestGrantedKind\n'),
    );

    // Stop, then a taken naming no proposal: the stop's answer loses the
    // tip to it, so only the taken itself is left to answer the grant.
    _written(
      await writer.write(
        Kind.parse('file-driver-stopped')!,
        Uint8List.fromList(
          utf8.encode(
            jsonEncode({'suit': 'suit-1', 'run': run, 'result': 'exit-code'}),
          ),
        ),
      ),
    );
    _written(
      await writer.write(
        Kind.parse('file-request-taken')!,
        Uint8List.fromList(utf8.encode('{}')),
        previous: ObjectId.of(grant),
      ),
    );

    final lines = <String>[];
    unawaited(_runService(harness, say: lines.add));

    final answer = await _awaitAnswer(harness, proposedId);
    expect(
      answer,
      isNotNull,
      reason: 'the grant was left stuck behind an unreadable taken',
    );
    expect(
      Program.read.outcomeFromJson(answer!.result),
      isA<StoppedPartway<ReadResult>>(),
    );
    expect(lines, contains(contains('not a file-request-taken entry')));
  });

  test('a grant whose run was replaced by a new one is answered when its '
      'taken is read, not left for the new run\'s stop', () async {
    final writer = LogbookWriter(harness.socketPath);
    await _serving(writer);
    final proposedId = await _proposeReadAtRealPlace(writer, 0);
    await _runOnceAndDrain(harness, onRead: _grantRead);
    final grant = _entries(harness.journalDir).firstWhere(
      (bytes) => utf8
          .decode(bytes, allowMalformed: true)
          .startsWith('$fileRequestGrantedKind\n'),
    );

    // A new run with no stop before it ends the old one; the old run's
    // taken lands after, so the old run's end loses the tip to it.
    await _serving(writer);
    _written(
      await writer.write(
        Kind.parse('file-request-taken')!,
        Uint8List.fromList(
          utf8.encode(jsonEncode({'proposed': proposedId.hex})),
        ),
        previous: ObjectId.of(grant),
      ),
    );

    final lines = <String>[];
    unawaited(_runService(harness, say: lines.add));

    final answer = await _awaitAnswer(harness, proposedId);
    expect(
      answer,
      isNotNull,
      reason: 'the old run\'s taken grant was left for the new run\'s stop',
    );
    expect(
      Program.read.outcomeFromJson(answer!.result),
      isA<StoppedPartway<ReadResult>>(),
    );
    expect(lines, contains(contains('another entry extends it first')));
  });

  test('a grant kept after its suit\'s run stopped is answered NothingRan, '
      'not left for a later run\'s stop', () async {
    final writer = LogbookWriter(harness.socketPath);
    final run = await _serving(writer);
    final proposedId = await _proposeReadAtRealPlace(writer, 0);
    final sends = _HoldsGrants(LogbookClient(harness.socketPath));
    final lines = <String>[];
    unawaited(_runService(harness, sends: sends, say: lines.add));

    await sends.held.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('the service never granted the read'),
    );
    _written(
      await writer.write(
        Kind.parse('file-driver-stopped')!,
        Uint8List.fromList(
          utf8.encode(
            jsonEncode({'suit': 'suit-1', 'run': run, 'result': 'exit-code'}),
          ),
        ),
      ),
    );
    // The service is blocked on the held grant, so the stop is in the log
    // first: it reads the stop with nothing pending, then the grant.
    sends.release.complete();

    final answer = await _awaitAnswer(harness, proposedId);
    expect(
      answer,
      isNotNull,
      reason: 'a grant kept with no run open was left for a later stop',
    );
    expect(Program.read.outcomeFromJson(answer!.result), isA<NothingRan>());
    expect(_grantLines(harness.journalDir), hasLength(1));
  });

  test('an allow kept after its own validUntil is answered NothingRan, '
      'never granted', () async {
    final writer = LogbookWriter(harness.socketPath);
    await _serving(writer);
    final proposedId = await _proposeReadAtRealPlace(writer, 0);

    unawaited(_runService(harness, allowValidFor: Duration.zero));

    final answer = await _awaitAnswer(harness, proposedId);
    expect(
      answer,
      isNotNull,
      reason: 'the expired allow was not answered; granted instead?',
    );
    final outcome = Program.read.outcomeFromJson(answer!.result);
    expect(outcome, isA<NothingRan>());
    expect((outcome as NothingRan).why, contains('expired'));
    expect(_grantLines(harness.journalDir), isEmpty);
  });

  test('a proposal already answered by an outcome-of-proposed-action entry '
      'is not decided again on restart', () async {
    // No driver serving, so the granted read is answered by NothingRan
    // directly: an outcome entry, never a grant.
    final proposedId = await _proposeReadAtRealPlace(
      LogbookWriter(harness.socketPath),
      0,
    );
    var decided = 0;
    ReadRuling countAndGrant(Reads _) {
      decided++;
      return const GrantRead(by: null);
    }

    await _runOnceAndDrain(harness, onRead: countAndGrant);
    expect(decided, 1);
    final answer = await _awaitAnswer(harness, proposedId);
    expect(Program.read.outcomeFromJson(answer!.result), isA<NothingRan>());
    expect(_grantLines(harness.journalDir), isEmpty);

    await _runOnceAndDrain(harness, onRead: countAndGrant);
    expect(
      decided,
      1,
      reason:
          'answered must count an outcome entry, or a restart decides '
          'the same proposal again',
    );
  });

  test(
    'no driver serving when a file action is decided answers NothingRan, '
    'never a grant (file-grants-through-the-logbook, fixes issue #65)',
    () async {
      final writer = LogbookWriter(harness.socketPath);
      final proposedId = await _proposeReadAtRealPlace(writer, 0);

      unawaited(_runService(harness));

      final answer = await _awaitAnswer(harness, proposedId);
      expect(answer, isNotNull, reason: 'no answer within 2s');
      final outcome = Program.read.outcomeFromJson(answer!.result);
      expect(outcome, isA<NothingRan>());
      expect(
        (outcome as NothingRan).why,
        contains('no file driver is serving'),
      );
      expect(_grantLines(harness.journalDir), isEmpty);
    },
  );

  test('a suit\'s driver stopping answers each of its pending grants: '
      'NothingRan extending one never taken, StoppedPartway extending one '
      'that was', () async {
    final writer = LogbookWriter(harness.socketPath);
    final run = await _serving(writer);
    final (_, assignedHash) = await _admitAndAssign(writer);

    // Two proposals on the one trajectory, chained in sequence — a
    // second `_admitAndAssign` would refuse as "in-use loop-1": a loop
    // user has one open trajectory, not two, so both grants here have
    // to come from the same one.
    Future<ObjectId> proposeReadAt(int n, {required ObjectId previous}) async {
      final body = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'program': 'read',
            'place': [0, 0, n],
            'input': 'a.txt',
          }),
        ),
      );
      return _written(
        await writer.write(
          Kind.parse(ActionProposedByAgentLoop.kind)!,
          body,
          previous: previous,
        ),
      );
    }

    final neverTakenTip = await proposeReadAt(0, previous: assignedHash);
    final takenTip = await proposeReadAt(1, previous: neverTakenTip);
    final neverTaken = EntryId.parse(neverTakenTip.hex)!;
    final taken = EntryId.parse(takenTip.hex)!;

    final caughtUp = Completer<void>();
    unawaited(
      _runService(
        harness,
        say: (line) {
          if (line.contains('airlock service: live') && !caughtUp.isCompleted) {
            caughtUp.complete();
          }
        },
      ),
    );
    await caughtUp.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('service never reported caught up'),
    );
    // "airlock service: live" is said before the backlog's own buffered
    // proposals are considered (same race the task 100 test above works
    // around): a moment for both grants to actually land.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final grants = _grantLines(harness.journalDir);
    expect(grants, hasLength(2));

    // The driver takes `taken`'s grant, extending it as a driver does, but
    // never `neverTaken`'s, then stops — a crash mid-work, or a suit
    // handoff, same either way.
    final takenGrant = _entries(harness.journalDir).firstWhere((bytes) {
      final text = utf8.decode(bytes, allowMalformed: true);
      return text.startsWith('$fileRequestGrantedKind\n') &&
          text.contains('"proposed":"${taken.hex}"');
    });
    _written(
      await writer.write(
        Kind.parse('file-request-taken')!,
        Uint8List.fromList(utf8.encode(jsonEncode({'proposed': taken.hex}))),
        previous: ObjectId.of(takenGrant),
      ),
    );
    await writer.write(
      Kind.parse('file-driver-stopped')!,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({'suit': 'suit-1', 'run': run, 'result': 'exit-code'}),
        ),
      ),
    );

    final neverTakenAnswer = await _awaitAnswer(harness, neverTaken);
    expect(
      neverTakenAnswer,
      isNotNull,
      reason: 'the never-taken grant got no answer within 2s',
    );
    expect(
      Program.read.outcomeFromJson(neverTakenAnswer!.result),
      isA<NothingRan>(),
    );

    final takenAnswer = await _awaitAnswer(harness, taken);
    expect(
      takenAnswer,
      isNotNull,
      reason: 'the taken grant got no answer within 2s',
    );
    final takenOutcome = Program.read.outcomeFromJson(takenAnswer!.result);
    expect(takenOutcome, isA<StoppedPartway<ReadResult>>());
    expect(
      (takenOutcome as StoppedPartway<ReadResult>).why,
      contains('stopped before answering'),
    );
  });

  test('a new serving under a different run ends the previous one\'s own '
      'pending grant, with no stopped at all (a power loss, '
      'file-grants-through-the-logbook)', () async {
    final writer = LogbookWriter(harness.socketPath);
    await _serving(writer, run: 'run-a');
    final proposedId = await _proposeReadAtRealPlace(writer, 0);

    final caughtUp = Completer<void>();
    unawaited(
      _runService(
        harness,
        say: (line) {
          if (line.contains('airlock service: live') && !caughtUp.isCompleted) {
            caughtUp.complete();
          }
        },
      ),
    );
    await caughtUp.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('service never reported caught up'),
    );
    // Same race as above: a moment for the backlog's own grant to land
    // before the second `serving` is written.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(_grantLines(harness.journalDir), hasLength(1));

    // No `file-driver-stopped` at all, and a different run: the new
    // serving alone must still close out run-a's pending grant.
    await _serving(writer, run: 'run-b');

    final answer = await _awaitAnswer(harness, proposedId);
    expect(answer, isNotNull, reason: 'no answer within 2s');
    expect(Program.read.outcomeFromJson(answer!.result), isA<NothingRan>());
  });

  test('a stale file-driver-stopped, for a run already superseded by a new '
      'serving, never ends the one open now', () async {
    final writer = LogbookWriter(harness.socketPath);
    await _serving(writer, run: 'run-a');
    final proposedId = await _proposeReadAtRealPlace(writer, 0);

    final caughtUp = Completer<void>();
    unawaited(
      _runService(
        harness,
        say: (line) {
          if (line.contains('airlock service: live') && !caughtUp.isCompleted) {
            caughtUp.complete();
          }
        },
      ),
    );
    await caughtUp.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('service never reported caught up'),
    );
    // Same race as above: a moment for the backlog's own grant to land
    // before run-b is written — the proposal is only decided once
    // caught up, so the grant it answers must exist before run-b can
    // retroactively answer it, same as the test above.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(_grantLines(harness.journalDir), hasLength(1));

    // run-b ends run-a's own session, answering its pending grant.
    await _serving(writer, run: 'run-b');
    final answered = await _awaitAnswer(harness, proposedId);
    expect(answered, isNotNull, reason: 'run-b should have closed this out');

    // A stale stopped for run-a, arriving late, must leave run-b serving.
    await writer.write(
      Kind.parse('file-driver-stopped')!,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({'suit': 'suit-1', 'run': 'run-a', 'result': 'exit-code'}),
        ),
      ),
    );
    // A read proposed after it is granted only while run-b still serves;
    // had the stale stopped ended run-b, it would be answered "no file
    // driver is serving" with no grant, and this wait would time out.
    _written(
      await writer.write(
        Kind.parse(ActionProposedByAgentLoop.kind)!,
        utf8.encode(
          jsonEncode({
            'program': 'read',
            'place': [0, 0, 1],
            'input': 'b.txt',
          }),
        ),
        previous: ObjectId.parse(proposedId.hex),
      ),
    );
    await _awaitValue(
      () => _grantLines(harness.journalDir).length == 2 ? true : null,
    );
  });

  test('an allowed model call reads its model-request and model-request-piece '
      'entries back off the subscription, and the driver gets the joined '
      'text (regression: both kinds were missing from kindsTheAirlockReads, '
      'so entryOn always answered "not in the logbook" and every model call '
      'failed)', () async {
    final proposedId = await _proposeModelCall(
      LogbookWriter(harness.socketPath),
      'hello',
    );

    String? systemPromptAsked;
    String? requestAsked;
    final fakeModelDriver = _FakeAsksTheModel((system, request) {
      systemPromptAsked = system;
      requestAsked = request;
    });

    final signIn = ModelSignInName.parse('nick-claude-team')!;
    unawaited(
      _runService(
        harness,
        // Unlike every other test in this file, this one subscribes by
        // kindsTheAirlockReads, exactly as bin/airlock_service.dart does
        // in production: the bug this test guards against only shows up
        // when the subscription is actually filtered by kind, which a
        // bare .subscribe() (reading every kind) can never catch.
        subscribe: () =>
            LogbookReader(harness.readSocketPath!)
                .subscribe(kinds: kindsTheAirlockReads),
        onModelCall: (_) => GrantModelCall(
          CallGoesAsStartingModel(
            ModelAndSignIn(
              signIn: signIn,
              model: ModelName.parse('claude-opus-5-5')!,
            ),
            rules: fakeEntryId(Uint8List.fromList([0])),
          ),
        ),
        modelDriverOf: (asked) => asked == signIn
            ? ModelDriver.named(DriverName.parse('model-driver')!)
            : null,
        driversFor: (_) =>
            (files: null, programs: null, web: null, model: fakeModelDriver),
      ),
    );

    final answer = await _awaitAnswer(harness, proposedId);
    expect(answer, isNotNull, reason: 'no answer within 2s');
    final outcome = Program.askTheModel.outcomeFromJson(answer!.result);
    expect(
      outcome,
      isA<Ran<ModelReply>>(),
      reason:
          'entryOn must find the model-request/model-request-piece '
          'entries, not answer NothingRan("… is not in the logbook") '
          '(regression). Got: '
          '${outcome is NothingRan ? outcome.why : outcome}',
    );
    expect(systemPromptAsked, 'hello');
    expect(requestAsked, 'hello');
  });

  test(
    'builds each trajectory\'s drivers from its own suit, not one fixed set',
    () async {
      final proposedId = await _proposeReadAtRealPlace(
        LogbookWriter(harness.socketPath),
        0,
        suit: 'suit-2',
      );

      final seenSuits = <Suit>[];
      unawaited(
        _runService(
          harness,
          driversFor: (suit) {
            seenSuits.add(suit);
            return _noDrivers(suit);
          },
        ),
      );

      final answer = await _awaitAnswer(harness, proposedId);
      expect(answer, isNotNull, reason: 'no answer within 2s');
      expect(seenSuits, [Suit.parse('suit-2')]);
    },
  );

  test('reads a rules-version entry with a web-requests row as rules, never '
      'skipping it, and still decides a proposal under it', () async {
    final proposedId = await _proposeReadAtRealPlace(
      LogbookWriter(harness.socketPath),
      0,
      rulesVersion: {
        'format': 'v1',
        'startingModel': {
          'signIn': 'nick-claude-team',
          'model': 'claude-opus-5-5',
        },
        'people': <String, Object?>{},
        'rules': [
          {
            'name': 'web-row',
            'where': 'anywhere',
            'allows': {
              'kind': 'makeWebRequests',
              'grant': {
                'to': {
                  'kind': 'addressesUnder',
                  'prefix': {
                    'origin': 'https://smba.trafficmanager.net',
                    'pathPrefix': '/',
                  },
                },
                'goesAs': {'kind': 'signIn', 'signIn': 'cam-teams'},
              },
            },
          },
        ],
      },
    );

    unawaited(_runService(harness));

    final answer = await _awaitAnswer(harness, proposedId);
    expect(answer, isNotNull, reason: 'no answer within 2s');
    final outcome = Program.read.outcomeFromJson(answer!.result);
    // Granted, then not carried out for lack of a file driver: never
    // fail-closed for lack of rules.
    expect(outcome, isA<NothingRan>());
    expect((outcome as NothingRan).why, contains('no file driver is serving'));
    expect(
      _skippedEntryLines(harness.journalDir),
      isEmpty,
      reason: 'the rules-version entry should have read as rules, not skipped',
    );
  });

  test(
    'proposalsEnabled: false ignores a proposed entry outright (task 20)',
    () async {
      // A real place, so with the gate open this would be decided and
      // answered: the missing answer is the gate's doing alone.
      final proposedId = await _proposeReadAtRealPlace(
        LogbookWriter(harness.socketPath),
        0,
      );

      await _runOnceAndDrain(
        harness,
        onRead: _grantRead,
        proposalsEnabled: false,
      );
      expect(
        await _awaitAnswer(
          harness,
          proposedId,
          timeout: const Duration(milliseconds: 100),
        ),
        isNull,
        reason: 'the run has drained, so no answer is late: the gate held',
      );

      // The same backlog with the gate open is answered, so the place is
      // real and the gate alone kept it unanswered above.
      await _runOnceAndDrain(harness, onRead: _grantRead);
      expect(await _awaitAnswer(harness, proposedId), isNotNull);
    },
  );

  test(
    'an admitted entry with unreadable makeup is skipped, not crashed, and '
    'the proposed entry it starves of makeup is fail-closed-rejected (task 38)',
    () async {
      final rulesVersion = _fakeRulesVersionEntry();
      final admittedBody = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'decisionFormat': 2,
            'event': ObjectId.of(utf8.encode('fake event')).hex,
            'by': 'rules',
            'translatedEvent': {
              'case': 'message-said',
              'addressInExternalSystem': 'fake:address-unreadable',
            },
            'startsMission': true,
            'startsTrajectory': true,
            // Not a valid TrajectoryMakeup shape: readForTrajectoryFollowers
            // reads this as UnreadableForTrajectoryFollowers rather than a
            // makeup.
            'trajectoryMakeup': <String, Object?>{},
            'startsTurn': true,
          }),
        ),
      );
      final admitted = _fakeEntry(
        'event-admitted-to-mission',
        null,
        admittedBody,
      );
      final trajectoryId = fakeTrajectoryId(admitted.recorded);

      final assignedBody = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'trajectory': trajectoryId.hex,
            'mission': fakeMissionId(admitted.recorded).hex,
            'loopUser': 'loop-1',
            'suit': 'suit-1',
          }),
        ),
      );
      final assigned = _fakeEntry(
        'users-assigned-to-trajectory',
        null,
        assignedBody,
        trajectory: trajectoryId,
      );

      final proposedBody = Uint8List.fromList(
        utf8.encode(jsonEncode({'program': 'read', 'place': 1, 'input': ''})),
      );
      final proposed = _fakeEntry(
        ActionProposedByAgentLoop.kind,
        assigned.id,
        proposedBody,
        trajectory: trajectoryId,
      );
      final refusals = <AirlockRefusalOfUndecidedEntry>[];
      unawaited(
        _runService(
          harness,
          subscribe: () => Stream.fromIterable([
            rulesVersion,
            admitted,
            assigned,
            proposed,
            const CaughtUp(null),
          ]),
          writeRefusal: _recordInto(refusals),
        ),
      );

      // Refused because its trajectory will never have rules, not
      // crash-looped: the proposal is still answered.
      await _awaitValue(() => refusals.isEmpty ? null : refusals);
      expect(
        refusals.single,
        AirlockRefusalOfUndecidedEntry.onTrajectoryNeverDecided(
          proposed.recorded,
          TrajectoryNeverDecided.admissionUnreadable,
        ),
      );

      // The unreadable admitted entry itself was logged (site 2), not
      // thrown past.
      expect(_skippedEntryLines(harness.journalDir), isNotEmpty);
    },
  );

  test('a proposed entry with invalid UTF-8 bytes is fail-closed-rejected, '
      'not crashed: a loop user may write any bytes under its own kind, and '
      'consider() decoded them before ActionProposedByAgentLoop.read ever '
      'got a chance to refuse them cleanly', () async {
    final rulesVersion = _fakeRulesVersionEntry();
    final admittedBody = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'decisionFormat': 2,
          'event': ObjectId.of(utf8.encode('fake event')).hex,
          'by': 'rules',
          'translatedEvent': {
            'case': 'message-said',
            'addressInExternalSystem': 'fake:address-utf8',
          },
          'startsMission': true,
          'startsTrajectory': true,
          'trajectoryMakeup': _makeupJson,
          'startsTurn': true,
        }),
      ),
    );
    final admitted = _fakeEntry(
      'event-admitted-to-mission',
      null,
      admittedBody,
    );
    final trajectoryId = fakeTrajectoryId(admitted.recorded);

    final assignedBody = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'trajectory': trajectoryId.hex,
          'mission': fakeMissionId(admitted.recorded).hex,
          'loopUser': 'loop-1',
          'suit': 'suit-1',
        }),
      ),
    );
    final assigned = _fakeEntry(
      'users-assigned-to-trajectory',
      null,
      assignedBody,
      trajectory: trajectoryId,
    );

    final malformedProposed = _fakeEntry(
      ActionProposedByAgentLoop.kind,
      assigned.id,
      Uint8List.fromList([0xFF, 0xFE, 0x00]),
      trajectory: trajectoryId,
    );
    final proposedId = fakeEntryId(malformedProposed.recorded);

    final refusals = <AirlockRefusalOfUndecidedEntry>[];
    unawaited(
      _runService(
        harness,
        subscribe: () => Stream.fromIterable([
          rulesVersion,
          admitted,
          assigned,
          malformedProposed,
          const CaughtUp(null),
        ]),
        writeRefusal: _recordInto(refusals),
      ),
    );

    // Refused, not crash-looped: the service survived reading it.
    await _awaitValue(() => refusals.isEmpty ? null : refusals);
    expect(refusals.single.entry, proposedId);
    expect(refusals.single.why, isA<NotAProposal>());
  });

  test('an outcome-of-proposed-action entry with invalid UTF-8 bytes is '
      'skipped, not crashed: a loop user may write any bytes under its own '
      'kind, and utf8.decode throws on them before '
      'readOutcomeOfProposedAction ever sees the JSON', () async {
    final trajectory = fakeTrajectoryId(
      utf8.encode('fake trajectory for malformed result'),
    );
    // Extends the first decision the service reads, so the service finds
    // the proposal it answers by its chain and goes on to decode the body.
    Entry? malformedResult;
    final entryIndex = EntryIndex();
    Object? died;
    unawaited(
      _runService(
        harness,
        subscribe: () async* {
          await for (final item in LogbookReader(
            harness.readSocketPath!,
          ).subscribe()) {
            yield item;
            if (malformedResult != null) continue;
            if (item case Entry(:final kind, :final id)
                when kind == Kind.parse(AirlockDecisionOnAction.kind)) {
              yield malformedResult = _fakeEntry(
                outcomeOfProposedActionKind,
                id,
                Uint8List.fromList([0xFF, 0xFE, 0x00]),
                trajectory: trajectory,
              );
            }
          }
        },
        entryIndex: entryIndex,
      ).catchError((Object e) => died = e),
    );

    await _proposeReadAtRealPlace(LogbookWriter(harness.socketPath), 0);
    await _awaitValue(() => malformedResult);
    // A moment for the service to read the malformed result after it.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(died, isNull, reason: 'service died on the malformed result');

    // Not indexed with silently-corrupted content: entryIndex still
    // knows this entry's trajectory (so ownership/liveness lookups still
    // work), even though its body couldn't be decoded.
    expect(entryIndex.trajectoryOf(malformedResult!.id), trajectory);
  });

  test(
    'a malformed users-assigned-to-trajectory entry is skipped, not '
    'crashed, and the service keeps serving other trajectories (task 38)',
    () async {
      // _decodeAssigned cannot read this: missing `suit`.
      final malformedAssigned = _fakeEntry(
        'users-assigned-to-trajectory',
        null,
        Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'trajectory': fakeTrajectoryId(utf8.encode('fake trajectory'))
                  .hex,
              'mission': fakeMissionId(utf8.encode('fake mission')).hex,
              'loopUser': 'loop-1',
            }),
          ),
        ),
      );

      // The one fake, malformed entry first, then the real subscription —
      // so a well-formed trajectory proposed afterward through the real
      // writer reaches this same running service, proving it's still
      // alive, not just that it accepted one fake entry.
      unawaited(
        _runService(
          harness,
          subscribe: () async* {
            yield malformedAssigned;
            yield* LogbookReader(harness.readSocketPath!).subscribe();
          },
        ),
      );

      // A well-formed trajectory proposed afterward (through the real
      // writer, since this one is well-formed) still gets answered — proof
      // the malformed assigned entry didn't kill the service.
      final writer = LogbookWriter(harness.socketPath);
      final proposedId = await _proposeReadAtRealPlace(writer, 0);
      final answer = await _awaitAnswer(harness, proposedId);
      expect(answer, isNotNull, reason: 'service died after the skip');

      expect(_skippedEntryLines(harness.journalDir), isNotEmpty);
    },
  );

  test(
    'passes a trajectory\'s own replyEndpoint from its admitted entry to '
    'onTrajectoryStarted (infra task 215: the replyEndpoint:null gap)',
    () async {
      final rulesVersion = _fakeRulesVersionEntry();
      final admittedBody = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'decisionFormat': 2,
            'event': ObjectId.of(utf8.encode('fake event')).hex,
            'by': 'rules',
            'translatedEvent': {
              'case': 'message-said',
              'addressInExternalSystem': 'fake:address-reply',
              'replyEndpoint': {
                'case': 'under-web-address',
                'addressPrefix': {
                  'origin': 'https://smba.trafficmanager.net',
                  'pathPrefix': '/v3/conversations/c/activities/',
                },
              },
            },
            'startsMission': true,
            'startsTrajectory': true,
            'trajectoryMakeup': _makeupJson,
            'startsTurn': true,
          }),
        ),
      );
      final admitted = _fakeEntry(
        'event-admitted-to-mission',
        null,
        admittedBody,
      );
      final trajectoryId = fakeTrajectoryId(admitted.recorded);

      final started = Completer<(TrajectoryId, ReplyEndpoint?)>();
      unawaited(
        _runService(
          harness,
          subscribe: () => Stream.fromIterable([
            rulesVersion,
            admitted,
            const CaughtUp(null),
          ]),
          onTrajectoryStarted:
              (trajectory, at, makeup, admission, replyEndpoint) {
                if (!started.isCompleted) {
                  started.complete((trajectory, replyEndpoint));
                }
              },
        ),
      );

      final (gotTrajectory, gotReplyEndpoint) = await started.future.timeout(
        const Duration(seconds: 2),
      );
      expect(gotTrajectory, trajectoryId);
      expect(
        gotReplyEndpoint,
        RepliesUnderWebAddress(
          AddressPrefix.of(
            Origin.parse('https://smba.trafficmanager.net')!,
            PathPrefix.parse('/v3/conversations/c/activities/')!,
          ),
        ),
      );
    },
  );

  test('passes a pinned-body-fields replyEndpoint (a Slack channel) through '
      'too, for its own grant to read, never narrowed to a web '
      'address', () async {
    final slackChannel = RepliesWithPinnedBodyFields.at(
      origin: Origin.parse('https://slack.com')!,
      path: WebPath.parse('/api/chat.postMessage')!,
      pinned: PinnedBodyFields.pinning({
        BodyFieldName.parse('channel')!: 'C1234567',
      }, textField: BodyFieldName.parse('text')!)!,
    )!;
    final rulesVersion = _fakeRulesVersionEntry();
    final admittedBody = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'decisionFormat': 2,
          'event': ObjectId.of(utf8.encode('fake slack event')).hex,
          'by': 'rules',
          'translatedEvent': {
            'case': 'message-said',
            'addressInExternalSystem': 'fake:address-slack',
            'replyEndpoint': encodeReplyEndpoint(slackChannel),
          },
          'startsMission': true,
          'startsTrajectory': true,
          'trajectoryMakeup': _makeupJson,
          'startsTurn': true,
        }),
      ),
    );
    final admitted = _fakeEntry(
      'event-admitted-to-mission',
      null,
      admittedBody,
    );
    final trajectoryId = fakeTrajectoryId(admitted.recorded);

    final started = Completer<(TrajectoryId, ReplyEndpoint?)>();
    unawaited(
      _runService(
        harness,
        subscribe: () =>
            Stream.fromIterable([rulesVersion, admitted, const CaughtUp(null)]),
        onTrajectoryStarted:
            (trajectory, at, makeup, admission, replyEndpoint) {
              if (!started.isCompleted) {
                started.complete((trajectory, replyEndpoint));
              }
            },
      ),
    );

    final (gotTrajectory, gotReplyEndpoint) = await started.future.timeout(
      const Duration(seconds: 2),
    );
    expect(gotTrajectory, trajectoryId);
    expect(gotReplyEndpoint, slackChannel);
  });

  test('a proposal arriving before its trajectory has rules or suit is held, '
      'not refused, and decided for real once they arrive late (task 55, '
      'Case A)', () async {
    final rulesVersion = _fakeRulesVersionEntry();
    final admittedBody = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'decisionFormat': 2,
          'event': ObjectId.of(utf8.encode('fake event')).hex,
          'by': 'rules',
          'translatedEvent': {
            'case': 'message-said',
            'addressInExternalSystem': 'fake:address-casea',
          },
          'startsMission': true,
          'startsTrajectory': true,
          'trajectoryMakeup': _makeupJson,
          'startsTurn': true,
        }),
      ),
    );
    final admitted = _fakeEntry(
      'event-admitted-to-mission',
      null,
      admittedBody,
    );
    final trajectoryId = fakeTrajectoryId(admitted.recorded);

    final assignedBody = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'trajectory': trajectoryId.hex,
          'mission': fakeMissionId(admitted.recorded).hex,
          'loopUser': 'loop-1',
          'suit': 'suit-1',
        }),
      ),
    );
    final assigned = _fakeEntry(
      'users-assigned-to-trajectory',
      null,
      assignedBody,
      trajectory: trajectoryId,
    );

    final proposedBody = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'program': 'read',
          'place': [0, 0, 0],
          'input': 'a.txt',
        }),
      ),
    );
    final proposed = _fakeEntry(
      ActionProposedByAgentLoop.kind,
      assigned.id,
      proposedBody,
      trajectory: trajectoryId,
    );
    final proposedId = fakeEntryId(proposed.recorded);

    // Stored in the order the logbook needs, then handed to the service
    // in the order this test is about.
    final writer = LogbookWriter(harness.socketPath);
    for (final entry in [rulesVersion, admitted, assigned, proposed]) {
      await _store(writer, entry);
    }

    unawaited(
      _runService(
        harness,
        // The suit arrives, then the proposal — with no rules at all yet.
        // The pre-task-55 behaviour (consider()'s no-rules branch
        // refusing immediately) would answer this Refused right here,
        // before the admitted entry carrying its makeup ever got a chance
        // to arrive.
        subscribe: () async* {
          yield rulesVersion;
          yield assigned;
          yield proposed;
          yield const CaughtUp(null);
          await Future<void>.delayed(const Duration(milliseconds: 300));
          yield admitted;
        },
      ),
    );

    final early = await _awaitAnswer(
      harness,
      proposedId,
      timeout: const Duration(milliseconds: 150),
    );
    expect(early, isNull, reason: 'held, not yet answered while no rules');

    final answer = await _awaitAnswer(harness, proposedId);
    expect(answer, isNotNull, reason: 'no answer after rules arrived late');
    final outcome = Program.read.outcomeFromJson(answer!.result);
    // Decided for real, then not carried out for lack of a file driver:
    // never refused for having no rules or suit.
    expect(outcome, isA<NothingRan>());
    expect((outcome as NothingRan).why, contains('no file driver is serving'));
  });

  test('a trajectory that closes before it ever got rules or suit refuses '
      'what it was holding, rather than leaving it waiting forever (task 55, '
      'Case A)', () async {
    final trajectoryId = fakeTrajectoryId(
      utf8.encode('fake trajectory that never gets rules'),
    );
    final mission = fakeMissionId(utf8.encode('fake mission'));

    final assigned = _fakeEntry(
      'users-assigned-to-trajectory',
      null,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'trajectory': trajectoryId.hex,
            'mission': mission.hex,
            'loopUser': 'loop-1',
            'suit': 'suit-1',
          }),
        ),
      ),
      trajectory: trajectoryId,
    );

    final proposed = _fakeEntry(
      ActionProposedByAgentLoop.kind,
      assigned.id,
      Uint8List.fromList(
        utf8.encode(jsonEncode({'program': 'read', 'place': 1, 'input': ''})),
      ),
      trajectory: trajectoryId,
    );
    final closed = _fakeEntry(
      'trajectory-closed',
      null,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'decisionFormat': 2,
            'by': 'person',
            'trajectory': trajectoryId.hex,
            'mission': mission.hex,
            'operator': 'nick',
            'reason': 'test',
          }),
        ),
      ),
    );

    // A trajectory that was never admitted can't be stored, so the
    // refusal is recorded here rather than written.
    final refusals = <AirlockRefusalOfUndecidedEntry>[];
    unawaited(
      _runService(
        harness,
        // No admitted entry ever arrives for this trajectory: its suit
        // is known, its rules never are, and then it closes.
        subscribe: () async* {
          yield assigned;
          yield proposed;
          yield const CaughtUp(null);
          await Future<void>.delayed(const Duration(milliseconds: 150));
          yield closed;
        },
        writeRefusal: _recordInto(refusals),
      ),
    );

    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(refusals, isEmpty, reason: 'held, not yet refused before closure');

    await _awaitValue(() => refusals.isEmpty ? null : refusals);
    expect(
      refusals.single,
      AirlockRefusalOfUndecidedEntry.onTrajectoryNeverDecided(
        proposed.recorded,
        TrajectoryNeverDecided.closedBeforeRulesAndSuit,
      ),
    );
  });

  test('a call-settings-chosen entry a MayChooseCallSettings row covers is '
      'allowed: written as an airlock-allowed-call-settings-choice entry '
      'naming the row/person/rules/settings, and onCallSettingsChosen '
      'fires with the trajectory and the same decision', () async {
    final writer = LogbookWriter(harness.socketPath);
    const seed = 'cs-allowed-event';
    final (trajectoryId, _) = await _admitAndAssign(
      writer,
      rulesVersion: _rulesVersionWithChooseCallSettingsRow(),
      seed: seed,
    );
    await writer.write(
      Kind.parse('call-settings-chosen')!,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode(
            _fakeCallSettingsChosenBody(
              event: ObjectId.of(utf8.encode(seed)).hex,
            ),
          ),
        ),
      ),
    );

    TrajectoryId? firedTrajectory;
    CallChoiceDecision? firedDecision;
    unawaited(
      _runService(
        harness,
        onCallSettingsChosen: (trajectory, decision) {
          firedTrajectory = trajectory;
          firedDecision = decision;
        },
      ),
    );

    final written = await _awaitValue(() {
      final entries = _entriesOfKind(
        harness.journalDir,
        AirlockAllowedCallSettingsChoice.kind,
      );
      return entries.isEmpty ? null : entries.single;
    });
    final allowed = AirlockAllowedCallSettingsChoice.fromJson(written);
    expect(allowed.trajectoryId, trajectoryId);
    expect(allowed.chooser, ActorId.parse(_callSettingsChooser));
    expect(allowed.person, PersonName.parse(_callSettingsPerson));
    expect(allowed.row, RuleName.parse('nick-may-choose'));
    expect(allowed.settings.signIn, ModelSignInName.parse('nick-claude-team'));
    expect(allowed.settings.model, ModelName.parse('claude-opus-5-5'));
    expect(allowed.effortChosen, Effort.medium);
    expect(
      _entriesOfKind(harness.journalDir, AirlockRefusedCallSettingsChoice.kind),
      isEmpty,
    );

    await _awaitValue(() => firedTrajectory);
    expect(firedTrajectory, trajectoryId);
    expect(firedDecision!.allowed.row, RuleName.parse('nick-may-choose'));
  });

  test('a call-settings-chosen entry whose chooser resolves to no one on the '
      'rules version\'s people list is refused as ChooserIsOnNoList, writes '
      'no allowed choice, and never fires onCallSettingsChosen', () async {
    final writer = LogbookWriter(harness.socketPath);
    const seed = 'cs-no-list-event';
    final (trajectoryId, _) = await _admitAndAssign(
      writer,
      rulesVersion: _rulesVersionWithChooseCallSettingsRow(),
      seed: seed,
    );
    await writer.write(
      Kind.parse('call-settings-chosen')!,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode(
            _fakeCallSettingsChosenBody(
              event: ObjectId.of(utf8.encode(seed)).hex,
              chooser: 'teams:unknown-account',
            ),
          ),
        ),
      ),
    );

    var onCallSettingsChosenCalled = false;
    unawaited(
      _runService(
        harness,
        onCallSettingsChosen: (trajectory, decision) {
          onCallSettingsChosenCalled = true;
        },
      ),
    );

    final written = await _awaitValue(() {
      final entries = _entriesOfKind(
        harness.journalDir,
        AirlockRefusedCallSettingsChoice.kind,
      );
      return entries.isEmpty ? null : entries.single;
    });
    final refused = AirlockRefusedCallSettingsChoice.fromJson(written);
    expect(refused.trajectoryId, trajectoryId);
    expect(refused.chooser, ActorId.parse('teams:unknown-account'));
    expect(refused.reason, isA<ChooserIsOnNoList>());
    expect(
      _entriesOfKind(harness.journalDir, AirlockAllowedCallSettingsChoice.kind),
      isEmpty,
    );
    expect(onCallSettingsChosenCalled, isFalse);
  });

  test('a call-settings-chosen entry whose chooser is on the people list, but '
      'whose rules version has no row covering the settings, is refused as '
      'NoRowLetsPersonChoose', () async {
    final writer = LogbookWriter(harness.socketPath);
    const seed = 'cs-no-row-event';
    final (trajectoryId, _) = await _admitAndAssign(
      writer,
      rulesVersion: _rulesVersionWithPersonButNoRow,
      seed: seed,
    );
    await writer.write(
      Kind.parse('call-settings-chosen')!,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode(
            _fakeCallSettingsChosenBody(
              event: ObjectId.of(utf8.encode(seed)).hex,
            ),
          ),
        ),
      ),
    );

    unawaited(_runService(harness));

    final written = await _awaitValue(() {
      final entries = _entriesOfKind(
        harness.journalDir,
        AirlockRefusedCallSettingsChoice.kind,
      );
      return entries.isEmpty ? null : entries.single;
    });
    final refused = AirlockRefusedCallSettingsChoice.fromJson(written);
    expect(refused.trajectoryId, trajectoryId);
    expect(refused.reason, isA<NoRowLetsPersonChoose>());
    expect(
      (refused.reason as NoRowLetsPersonChoose).person,
      PersonName.parse(_callSettingsPerson),
    );
    expect(
      _entriesOfKind(harness.journalDir, AirlockAllowedCallSettingsChoice.kind),
      isEmpty,
    );
  });

  test('a call-settings-chosen entry read before any rules-version is '
      'refused as NoRulesEntry — the one judging branch that never calls '
      'choiceUnderRules at all, since there is no rules version to judge '
      'against', () async {
    const seed = 'cs-norules-event';
    final admittedBody = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'decisionFormat': 2,
          'event': ObjectId.of(utf8.encode(seed)).hex,
          'by': 'rules',
          'translatedEvent': {
            'case': 'message-said',
            'addressInExternalSystem': 'fake:address-norules',
          },
          'startsMission': true,
          'startsTrajectory': true,
          'trajectoryMakeup': _makeupJson,
          'startsTurn': true,
        }),
      ),
    );
    final admitted = _fakeEntry(
      'event-admitted-to-mission',
      null,
      admittedBody,
    );
    final trajectoryId = fakeTrajectoryId(admitted.recorded);

    final assignedBody = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'trajectory': trajectoryId.hex,
          'mission': fakeMissionId(admitted.recorded).hex,
          'loopUser': 'loop-1',
          'suit': 'suit-1',
        }),
      ),
    );
    final assigned = _fakeEntry(
      'users-assigned-to-trajectory',
      null,
      assignedBody,
      trajectory: trajectoryId,
    );

    final choice = _fakeEntry(
      'call-settings-chosen',
      null,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode(
            _fakeCallSettingsChosenBody(
              event: ObjectId.of(utf8.encode(seed)).hex,
            ),
          ),
        ),
      ),
    );

    unawaited(
      _runService(
        harness,
        subscribe: () => Stream.fromIterable([
          admitted,
          assigned,
          choice,
          const CaughtUp(null),
        ]),
      ),
    );

    final written = await _awaitValue(() {
      final entries = _entriesOfKind(
        harness.journalDir,
        AirlockRefusedCallSettingsChoice.kind,
      );
      return entries.isEmpty ? null : entries.single;
    });
    final refused = AirlockRefusedCallSettingsChoice.fromJson(written);
    expect(refused.trajectoryId, trajectoryId);
    expect(refused.reason, isA<NoRulesEntry>());
  });

  for (final live in [false, true]) {
    test('a call-settings-chosen entry written before its event\'s admission '
        'is held, and judged once the admission arrives '
        '(${live ? 'live' : 'in the backlog'})', () async {
      final writer = LogbookWriter(harness.socketPath);
      const seed = 'cs-admitted-after-choice';
      Future<void> writeChoice() => writer.write(
        Kind.parse('call-settings-chosen')!,
        Uint8List.fromList(
          utf8.encode(
            jsonEncode(
              _fakeCallSettingsChosenBody(
                event: ObjectId.of(utf8.encode(seed)).hex,
              ),
            ),
          ),
        ),
      );
      final said = <String>[];
      if (live) {
        final caughtUp = Completer<void>();
        unawaited(
          _runService(
            harness,
            say: (line) {
              said.add(line);
              if (line.contains('airlock service: live') &&
                  !caughtUp.isCompleted) {
                caughtUp.complete();
              }
            },
          ),
        );
        await caughtUp.future;
        await writeChoice();
        await _awaitValue(
          () => said.any((line) => line.contains('held until it has one'))
              ? true
              : null,
        );
      } else {
        await writeChoice();
      }
      final (trajectoryId, _) = await _admitAndAssign(
        writer,
        rulesVersion: _rulesVersionWithChooseCallSettingsRow(),
        seed: seed,
      );
      if (!live) unawaited(_runService(harness, say: said.add));

      final written = await _awaitValue(() {
        final entries = _entriesOfKind(
          harness.journalDir,
          AirlockAllowedCallSettingsChoice.kind,
        );
        return entries.isEmpty ? null : entries.single;
      });
      expect(
        AirlockAllowedCallSettingsChoice.fromJson(written).trajectoryId,
        trajectoryId,
      );
      expect(said, anyElement(contains('held until it has one')));
    });
  }

  test('a call-settings-chosen entry whose judgment is later in the backlog '
      '(the shape a restart reads) is never judged again — a fabricated '
      'judgment pins the rebuild itself, rather than relying on the '
      'write\'s own content-addressing to mask a re-judge', () async {
    final rulesVersion = _fakeEntry(
      'rules-version',
      null,
      Uint8List.fromList(
        utf8.encode(jsonEncode(_rulesVersionWithChooseCallSettingsRow())),
      ),
    );
    const seed = 'cs-twice-event';
    final admittedBody = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'decisionFormat': 2,
          'event': ObjectId.of(utf8.encode(seed)).hex,
          'by': 'rules',
          'translatedEvent': {
            'case': 'message-said',
            'addressInExternalSystem': 'fake:address-twice',
          },
          'startsMission': true,
          'startsTrajectory': true,
          'trajectoryMakeup': _makeupJson,
          'startsTurn': true,
        }),
      ),
    );
    final admitted = _fakeEntry(
      'event-admitted-to-mission',
      null,
      admittedBody,
    );
    final trajectoryId = fakeTrajectoryId(admitted.recorded);

    final assignedBody = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'trajectory': trajectoryId.hex,
          'mission': fakeMissionId(admitted.recorded).hex,
          'loopUser': 'loop-1',
          'suit': 'suit-1',
        }),
      ),
    );
    final assigned = _fakeEntry(
      'users-assigned-to-trajectory',
      null,
      assignedBody,
      trajectory: trajectoryId,
    );

    final choice = _fakeEntry(
      'call-settings-chosen',
      null,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode(
            _fakeCallSettingsChosenBody(
              event: ObjectId.of(utf8.encode(seed)).hex,
            ),
          ),
        ),
      ),
    );
    final choiceEntryId = EntryId.parse(choice.id.hex)!;

    // A fabricated echo of the decision [choice] would get, naming
    // [choiceEntryId]: not what this run's own judging actually writes
    // (this test never inspects that), but exactly the shape
    // judgedChoices rebuilds from — a prior run's own decision, already
    // in the backlog, read back before the duplicate [choice] below.
    final echoAllowed = _fakeEntry(
      AirlockAllowedCallSettingsChoice.kind,
      null,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'trajectory': trajectoryId.hex,
            'choice': choiceEntryId.hex,
            'chooser': _callSettingsChooser,
            'person': _callSettingsPerson,
            'row': 'nick-may-choose',
            'rules': fakeEntryId(utf8.encode('fake rules version')).hex,
            'settings': {
              'signIn': 'nick-claude-team',
              'model': 'claude-opus-5-5',
            },
            'effortChosen': 'medium',
          }),
        ),
      ),
    );

    final sayLines = <String>[];
    unawaited(
      _runService(
        harness,
        // [echoAllowed] stands for a prior run's judgment of [choice],
        // after it in logbook order, as a restart reads it. [choice]
        // arriving again live, after the backlog, is skipped too.
        subscribe: () => Stream.fromIterable([
          rulesVersion,
          admitted,
          assigned,
          choice,
          echoAllowed,
          const CaughtUp(null),
          choice,
        ]),
        say: sayLines.add,
      ),
    );

    await _awaitValue(
      () => sayLines.where((l) => l.contains('already judged')).length == 2
          ? true
          : null,
    );
    // A moment for a buggy re-judge to land before asserting there
    // wasn't one.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(
      _entriesOfKind(harness.journalDir, AirlockAllowedCallSettingsChoice.kind),
      isEmpty,
      reason:
          'the backlog already holds a judgment of this choice, so this '
          'run judges it neither from the backlog nor live',
    );
  });

  test('an unreadable rules version withdraws the one before it', () async {
    final seen = <RulesVersion?>[];
    unawaited(
      _runService(
        harness,
        subscribe: () => Stream.fromIterable([
          _fakeEntry(
            'rules-version',
            null,
            utf8.encode(jsonEncode(_rulesVersionWithChooseCallSettingsRow())),
          ),
          _fakeEntry('rules-version', null, utf8.encode('{"not": "rules"}')),
          const CaughtUp(null),
        ]),
        onRulesVersion: seen.add,
      ),
    );

    await _awaitValue(() => seen.length == 2 ? seen : null);
    expect(seen.first, isNotNull);
    expect(
      seen.last,
      isNull,
      reason: 'a version that cannot be read may be a withdrawal',
    );
  });

  test('an older choice judged after a newer one was allowed does not '
      'displace it', () async {
    const seed = 'cs-order-event';
    final admitted = _fakeEntry(
      'event-admitted-to-mission',
      null,
      utf8.encode(
        jsonEncode({
          'decisionFormat': 2,
          'event': ObjectId.of(utf8.encode(seed)).hex,
          'by': 'rules',
          'translatedEvent': {
            'case': 'message-said',
            'addressInExternalSystem': 'fake:address-order',
          },
          'startsMission': true,
          'startsTrajectory': true,
          'trajectoryMakeup': _makeupJson,
          'startsTurn': true,
        }),
      ),
    );
    final trajectoryId = fakeTrajectoryId(admitted.recorded);
    Entry choice(String effort) {
      final body = _fakeCallSettingsChosenBody(
        event: ObjectId.of(utf8.encode(seed)).hex,
      );
      return _fakeEntry(
        'call-settings-chosen',
        null,
        utf8.encode(
          jsonEncode({
            ...body,
            'settings': {
              'signIn': 'nick-claude-team',
              'model': 'claude-opus-5-5',
              'effort': effort,
            },
          }),
        ),
      );
    }

    final older = choice('low');
    final newer = choice('high');
    final newerJudged = _fakeEntry(
      AirlockAllowedCallSettingsChoice.kind,
      null,
      utf8.encode(
        jsonEncode({
          'trajectory': trajectoryId.hex,
          'choice': newer.id.hex,
          'chooser': _callSettingsChooser,
          'person': _callSettingsPerson,
          'row': 'nick-may-choose',
          'rules': fakeEntryId(utf8.encode('fake rules version')).hex,
          'settings': {
            'signIn': 'nick-claude-team',
            'model': 'claude-opus-5-5',
          },
          'effortChosen': 'high',
        }),
      ),
    );
    final noted = <EntryId>[];
    // The stream ends after CaughtUp, so the service returns once it has
    // acted on all of it.
    await _runService(
      harness,
      subscribe: () => Stream.fromIterable([
        _fakeEntry(
          'rules-version',
          null,
          utf8.encode(jsonEncode(_rulesVersionWithChooseCallSettingsRow())),
        ),
        admitted,
        older,
        newer,
        newerJudged,
        const CaughtUp(null),
      ]),
      onCallSettingsChosen: (_, decision) =>
          noted.add(decision.allowed.choice),
    );

    final judged = _entriesOfKind(
      harness.journalDir,
      AirlockAllowedCallSettingsChoice.kind,
    );
    expect(
      judged,
      hasLength(1),
      reason: 'only the older choice is judged by this run: the newer one '
          'already has its judgment in the backlog',
    );
    expect(judged.single.string('choice'), older.id.hex);
    expect(
      noted.last,
      EntryId.parse(newer.id.hex),
      reason: 'the older choice was judged last, but it must not be in force',
    );
  });
}
