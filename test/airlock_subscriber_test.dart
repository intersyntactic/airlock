import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_airlock/is_airlock.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show
        PinnedBodyFields,
        RepliesUnderWebAddress,
        RepliesWithPinnedBodyFields,
        ReplyEndpoint;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show Kind;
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
List<JsonObject> _entriesOfKind(Directory journalDir, String kind) => [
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
      final proposedId = await _propose(LogbookWriter(harness.socketPath));

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );

      unawaited(
        runAirlockService(
          subscribe: () => LogbookReader(harness.readSocketPath!).subscribe(),
          airlock: airlock,
          driversFor: (_) =>
              const (files: null, programs: null, web: null, model: null),
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          say: (_) {},
        ),
      );

      final answer = await _awaitAnswer(harness, proposedId);
      expect(answer, isNotNull, reason: 'no answer within 2s');
      final outcome = decodeOutcome(
        answer!.result,
        (json, field) => decodeReadResult(json, field),
      );
      // _propose's own place (`1`) is not a parseable PlaceInTrajectory, so
      // this never reaches _consider: it is answered as Rejected, the same
      // NothingRan shape a real decide-then-carry-out would also produce
      // with every driver slot null. What this test actually proves is
      // that *something* answers the proposal end to end.
      expect(outcome, isA<NothingRan>());
    },
  );

  test('an allowed read writes a file-request-granted entry, and rebuilding '
      "answered from it stops a restart deciding the same proposal twice "
      '(task 100)', () async {
    final writer = LogbookWriter(harness.socketPath);
    await _serving(writer);
    final proposedId = await _proposeReadAtRealPlace(writer, 0);
    // Counts decide() calls, not journal entries: a re-decide of this
    // exact proposal writes byte-identical decision/grant bodies, which
    // the logbook's content-addressed store answers as AlreadyRecorded
    // rather than a new entry — so counting entries after a restart
    // cannot tell "answered skipped the re-decide" from "re-decided, but
    // the write deduped" (caught in review: Noether named this exact gap
    // after the first fix for the test's race had already landed).
    // Whether decide() ran again is the one signal neither dedup nor
    // retiming can mask.
    var decided = 0;

    // A true restart, not two services racing: each run is caught up on
    // the whole backlog, given a moment past that to act on anything it
    // decided to do, and drained to a stop before the next run starts —
    // so the second run's count is of what THAT run did, not a poll an
    // already-finished first run could satisfy alone.
    Future<void> runOnce() async {
      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) {
          decided++;
          return const Allow.withNoPaths(by: null);
        },
        entryOn: entryIndex.entryOn,
      );
      final caughtUp = Completer<void>();
      final drain = StreamController<void>();
      final serviceDone = runAirlockService(
        subscribe: () => LogbookReader(harness.readSocketPath!).subscribe(),
        airlock: airlock,
        driversFor: (_) =>
            const (files: null, programs: null, web: null, model: null),
        proposalsEnabled: true,
        entryIndex: entryIndex,
        writeRejection: airlock.writeRejection,
        writeLogbookEntry: airlock.writeLogbookEntry,
        writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
        writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
        writeFileGrantOutcome: airlock.writeFileGrantOutcome,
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
      // No result ever follows a grant, so there is nothing to await but
      // a moment for a (buggy) re-decide to land before draining.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      drain.add(null);
      await drain.close();
      await serviceDone.timeout(
        const Duration(seconds: 2),
        onTimeout: () => fail('service did not drain to a stop'),
      );
    }

    await runOnce();
    expect(decided, 1);
    final grants = _grantLines(harness.journalDir);
    expect(grants, hasLength(1));
    final body = JsonObject.decode(
      grants.single.substring(grants.single.indexOf('{')),
    );
    expect(body.string('proposed'), proposedId.hex);

    // A second run over the same backlog is a restart: answered must
    // already count this proposal's grant, or decide() runs again. The
    // first run has fully drained before this one starts.
    await runOnce();
    expect(
      decided,
      1,
      reason:
          'answered must stop a restart from deciding the same '
          'proposal again',
    );
  });

  test(
    'no driver serving when a file action is decided answers NothingRan, '
    'never a grant (file-grants-through-the-logbook, fixes issue #65)',
    () async {
      final writer = LogbookWriter(harness.socketPath);
      final proposedId = await _proposeReadAtRealPlace(writer, 0);

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );
      unawaited(
        runAirlockService(
          subscribe: () => LogbookReader(harness.readSocketPath!).subscribe(),
          airlock: airlock,
          driversFor: (_) =>
              const (files: null, programs: null, web: null, model: null),
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          say: (_) {},
        ),
      );

      final answer = await _awaitAnswer(harness, proposedId);
      expect(answer, isNotNull, reason: 'no answer within 2s');
      final outcome = decodeOutcome(
        answer!.result,
        (json, field) => decodeReadResult(json, field),
      );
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

    final entryIndex = EntryIndex();
    final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
      LogbookClient(harness.socketPath),
      decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
      entryOn: entryIndex.entryOn,
    );
    final caughtUp = Completer<void>();
    unawaited(
      runAirlockService(
        subscribe: () => LogbookReader(harness.readSocketPath!).subscribe(),
        airlock: airlock,
        driversFor: (_) =>
            const (files: null, programs: null, web: null, model: null),
        proposalsEnabled: true,
        entryIndex: entryIndex,
        writeRejection: airlock.writeRejection,
        writeLogbookEntry: airlock.writeLogbookEntry,
        writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
        writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
        writeFileGrantOutcome: airlock.writeFileGrantOutcome,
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

    // The driver takes `taken`'s grant, but never `neverTaken`'s, then
    // stops — a crash mid-work, or a suit handoff, same either way.
    await writer.write(
      Kind.parse('file-request-taken')!,
      Uint8List.fromList(utf8.encode(jsonEncode({'proposed': taken.hex}))),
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
    expect(neverTakenAnswer, isNotNull, reason: 'no answer within 2s');
    expect(
      decodeOutcome(
        neverTakenAnswer!.result,
        (json, field) => decodeReadResult(json, field),
      ),
      isA<NothingRan>(),
    );

    final takenAnswer = await _awaitAnswer(harness, taken);
    expect(takenAnswer, isNotNull, reason: 'no answer within 2s');
    final takenOutcome = decodeOutcome(
      takenAnswer!.result,
      (json, field) => decodeReadResult(json, field),
    );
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

    final entryIndex = EntryIndex();
    final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
      LogbookClient(harness.socketPath),
      decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
      entryOn: entryIndex.entryOn,
    );
    final caughtUp = Completer<void>();
    unawaited(
      runAirlockService(
        subscribe: () => LogbookReader(harness.readSocketPath!).subscribe(),
        airlock: airlock,
        driversFor: (_) =>
            const (files: null, programs: null, web: null, model: null),
        proposalsEnabled: true,
        entryIndex: entryIndex,
        writeRejection: airlock.writeRejection,
        writeLogbookEntry: airlock.writeLogbookEntry,
        writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
        writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
        writeFileGrantOutcome: airlock.writeFileGrantOutcome,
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
    expect(
      decodeOutcome(
        answer!.result,
        (json, field) => decodeReadResult(json, field),
      ),
      isA<NothingRan>(),
    );
  });

  test('a stale file-driver-stopped, for a run already superseded by a new '
      'serving, never ends the one open now', () async {
    final writer = LogbookWriter(harness.socketPath);
    await _serving(writer, run: 'run-a');
    final proposedId = await _proposeReadAtRealPlace(writer, 0);

    final entryIndex = EntryIndex();
    final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
      LogbookClient(harness.socketPath),
      decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
      entryOn: entryIndex.entryOn,
    );
    final caughtUp = Completer<void>();
    unawaited(
      runAirlockService(
        subscribe: () => LogbookReader(harness.readSocketPath!).subscribe(),
        airlock: airlock,
        driversFor: (_) =>
            const (files: null, programs: null, web: null, model: null),
        proposalsEnabled: true,
        entryIndex: entryIndex,
        writeRejection: airlock.writeRejection,
        writeLogbookEntry: airlock.writeLogbookEntry,
        writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
        writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
        writeFileGrantOutcome: airlock.writeFileGrantOutcome,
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

    // A stale stopped for run-a, arriving late, must change nothing —
    // there is no second answer to write, and no crash either.
    await writer.write(
      Kind.parse('file-driver-stopped')!,
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({'suit': 'suit-1', 'run': 'run-a', 'result': 'exit-code'}),
        ),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(
      _entries(harness.journalDir).where((bytes) {
        final text = utf8.decode(bytes, allowMalformed: true);
        return text.startsWith('$outcomeOfProposedActionKind\n');
      }),
      hasLength(1),
      reason: 'the stale stopped must not write a second outcome',
    );
  });

  test(
    'an allowed model call reads its model-request and model-request-piece '
    'entries back off the subscription, and the driver gets the joined '
    'text (regression: both kinds were missing from kindsTheAirlockReads, '
    'so entryOn always answered "not in the logbook" and every model call '
    'failed)',
    () async {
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

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => Allow.toCallTheModel(
          CallGoesAsStartingModel(
            ModelAndSignIn(
              signIn: ModelSignInName.parse('nick-claude-team')!,
              model: ModelName.parse('claude-opus-5-5')!,
            ),
            rules: fakeEntryId(Uint8List.fromList([0])),
          ),
        ),
        entryOn: entryIndex.entryOn,
      );
      unawaited(
        runAirlockService(
          // Unlike every other test in this file, this one subscribes by
          // kindsTheAirlockReads, exactly as bin/airlock_service.dart does
          // in production: the bug this test guards against only shows up
          // when the subscription is actually filtered by kind, which a
          // bare .subscribe() (reading every kind) can never catch.
          subscribe: () => LogbookReader(
            harness.readSocketPath!,
          ).subscribe(kinds: kindsTheAirlockReads),
          airlock: airlock,
          driversFor: (_) =>
              (files: null, programs: null, web: null, model: fakeModelDriver),
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          writeAllowedCallSettingsChoice:
              airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice:
              airlock.writeRefusedCallSettingsChoice,
          say: (_) {},
        ),
      );

      final answer = await _awaitAnswer(harness, proposedId);
      expect(answer, isNotNull, reason: 'no answer within 2s');
      final outcome = decodeOutcome(
        answer!.result,
        (json, field) => ModelReply.fromJson(json),
      );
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
    },
  );

  test(
    'builds each trajectory\'s drivers from its own suit, not one fixed set',
    () async {
      final proposedId = await _propose(
        LogbookWriter(harness.socketPath),
        suit: 'suit-2',
      );

      final seenSuits = <Suit>[];
      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );

      unawaited(
        runAirlockService(
          subscribe: () => LogbookReader(harness.readSocketPath!).subscribe(),
          airlock: airlock,
          driversFor: (suit) {
            seenSuits.add(suit);
            return const (files: null, programs: null, web: null, model: null);
          },
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          say: (_) {},
        ),
      );

      final answer = await _awaitAnswer(harness, proposedId);
      expect(answer, isNotNull, reason: 'no answer within 2s');
      expect(seenSuits, [Suit.parse('suit-2')]);
    },
  );

  test(
    'reads the live rules version\'s own WhatMayLeaveThisMachine-equivalent '
    'grants (webRequestsMayReach), not just the trajectory\'s makeup',
    () async {
      final proposedId = await _propose(
        LogbookWriter(harness.socketPath),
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

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );

      unawaited(
        runAirlockService(
          subscribe: () => LogbookReader(harness.readSocketPath!).subscribe(),
          airlock: airlock,
          driversFor: (_) =>
              const (files: null, programs: null, web: null, model: null),
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          say: (_) {},
        ),
      );

      final answer = await _awaitAnswer(harness, proposedId);
      expect(answer, isNotNull, reason: 'no answer within 2s');
      final outcome = decodeOutcome(
        answer!.result,
        (json, field) => decodeReadResult(json, field),
      );
      // Decided and refused for lack of a driver, not fail-closed-rejected
      // for lack of rules: proves the rules-version entry was read, not
      // left unseen.
      expect(outcome, isA<NothingRan>());
      expect((outcome as NothingRan).why, isNot(contains('no rules or suit')));
      expect(
        _skippedEntryLines(harness.journalDir),
        isEmpty,
        reason:
            'the rules-version entry should have read as rules, not skipped',
      );
    },
  );

  test(
    'proposalsEnabled: false ignores a proposed entry outright (task 20)',
    () async {
      final proposedId = await _propose(LogbookWriter(harness.socketPath));

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );

      unawaited(
        runAirlockService(
          subscribe: () => LogbookReader(harness.readSocketPath!).subscribe(),
          airlock: airlock,
          driversFor: (_) =>
              const (files: null, programs: null, web: null, model: null),
          proposalsEnabled: false,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          say: (_) {},
        ),
      );

      final answer = await _awaitAnswer(
        harness,
        proposedId,
        timeout: const Duration(milliseconds: 500),
      );
      expect(answer, isNull, reason: 'the gate should have refused to act');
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
      final proposedId = fakeEntryId(proposed.recorded);

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );

      unawaited(
        runAirlockService(
          subscribe: () => Stream.fromIterable([
            rulesVersion,
            admitted,
            assigned,
            proposed,
            const CaughtUp(null),
          ]),
          airlock: airlock,
          driversFor: (_) =>
              const (files: null, programs: null, web: null, model: null),
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          say: (_) {},
        ),
      );

      // Fail-closed-rejected (site 1, consider()'s own no-rules branch),
      // not crash-looped: the proposal still gets an answer.
      final answer = await _awaitAnswer(harness, proposedId);
      expect(answer, isNotNull, reason: 'no answer within 2s');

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

    final entryIndex = EntryIndex();
    final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
      LogbookClient(harness.socketPath),
      decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
      entryOn: entryIndex.entryOn,
    );

    unawaited(
      runAirlockService(
        subscribe: () => Stream.fromIterable([
          rulesVersion,
          admitted,
          assigned,
          malformedProposed,
          const CaughtUp(null),
        ]),
        airlock: airlock,
        driversFor: (_) =>
            const (files: null, programs: null, web: null, model: null),
        proposalsEnabled: true,
        entryIndex: entryIndex,
        writeRejection: airlock.writeRejection,
        writeLogbookEntry: airlock.writeLogbookEntry,
        writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
        writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
        writeFileGrantOutcome: airlock.writeFileGrantOutcome,
        say: (_) {},
      ),
    );

    // Fail-closed-rejected, not crash-looped: the proposal still gets an
    // answer, proving the service survived decoding it.
    final answer = await _awaitAnswer(harness, proposedId);
    expect(answer, isNotNull, reason: 'service died on the malformed proposal');
  });

  test('an outcome-of-proposed-action entry with invalid UTF-8 bytes is '
      'skipped, not crashed: a loop user may write any bytes under its own '
      'kind, and utf8.decode throws on them before '
      'readOutcomeOfProposedAction ever sees the JSON', () async {
    final malformedResult = _fakeEntry(
      outcomeOfProposedActionKind,
      null,
      Uint8List.fromList([0xFF, 0xFE, 0x00]),
      trajectory: fakeTrajectoryId(
        utf8.encode('fake trajectory for malformed result'),
      ),
    );

    final entryIndex = EntryIndex();
    final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
      LogbookClient(harness.socketPath),
      decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
      entryOn: entryIndex.entryOn,
    );

    unawaited(
      runAirlockService(
        subscribe: () async* {
          yield malformedResult;
          yield* LogbookReader(harness.readSocketPath!).subscribe();
        },
        airlock: airlock,
        driversFor: (_) =>
            const (files: null, programs: null, web: null, model: null),
        proposalsEnabled: true,
        entryIndex: entryIndex,
        writeRejection: airlock.writeRejection,
        writeLogbookEntry: airlock.writeLogbookEntry,
        writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
        writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
        writeFileGrantOutcome: airlock.writeFileGrantOutcome,
        say: (_) {},
      ),
    );

    // A well-formed trajectory proposed afterward still gets answered —
    // proof the invalid-UTF-8 result entry didn't crash the run loop.
    final proposedId = await _propose(LogbookWriter(harness.socketPath));
    final answer = await _awaitAnswer(harness, proposedId);
    expect(answer, isNotNull, reason: 'service died on the malformed result');

    // Not indexed with silently-corrupted content: entryIndex still
    // knows this entry's trajectory (so ownership/liveness lookups still
    // work), even though its body couldn't be decoded.
    expect(
      entryIndex.trajectoryOf(malformedResult.id),
      malformedResult.trajectory,
    );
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

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );

      // The one fake, malformed entry first, then the real subscription —
      // so a well-formed trajectory proposed afterward through the real
      // writer reaches this same running service, proving it's still
      // alive, not just that it accepted one fake entry.
      unawaited(
        runAirlockService(
          subscribe: () async* {
            yield malformedAssigned;
            yield* LogbookReader(harness.readSocketPath!).subscribe();
          },
          airlock: airlock,
          driversFor: (_) =>
              const (files: null, programs: null, web: null, model: null),
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          say: (_) {},
        ),
      );

      // A well-formed trajectory proposed afterward (through the real
      // writer, since this one is well-formed) still gets answered — proof
      // the malformed assigned entry didn't kill the service.
      final writer = LogbookWriter(harness.socketPath);
      final proposedId = await _propose(writer);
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

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );

      final started = Completer<(TrajectoryId, ReplyEndpoint?)>();
      unawaited(
        runAirlockService(
          subscribe: () => Stream.fromIterable([
            rulesVersion,
            admitted,
            const CaughtUp(null),
          ]),
          airlock: airlock,
          driversFor: (_) =>
              const (files: null, programs: null, web: null, model: null),
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          say: (_) {},
          onTrajectoryStarted: (trajectory, at, replyEndpoint) {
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

  test('passes a Slack replyEndpoint through too, for its own grant to read '
      '(task 90: no longer narrowed to a web address here)', () async {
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
            'replyEndpoint': {
              'case': 'in-slack-conversation',
              'origin': 'https://slack.com',
              'channel': 'C1234567',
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

    final entryIndex = EntryIndex();
    final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
      LogbookClient(harness.socketPath),
      decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
      entryOn: entryIndex.entryOn,
    );

    final started = Completer<(TrajectoryId, ReplyEndpoint?)>();
    unawaited(
      runAirlockService(
        subscribe: () =>
            Stream.fromIterable([rulesVersion, admitted, const CaughtUp(null)]),
        airlock: airlock,
        driversFor: (_) =>
            const (files: null, programs: null, web: null, model: null),
        proposalsEnabled: true,
        entryIndex: entryIndex,
        writeRejection: airlock.writeRejection,
        writeLogbookEntry: airlock.writeLogbookEntry,
        writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
        writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
        writeFileGrantOutcome: airlock.writeFileGrantOutcome,
        say: (_) {},
        onTrajectoryStarted: (trajectory, at, replyEndpoint) {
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
      RepliesWithPinnedBodyFields.at(
        origin: Origin.parse('https://slack.com')!,
        path: WebPath.parse('/api/chat.postMessage')!,
        pinned: PinnedBodyFields.of(
          {'channel': 'C1234567'},
          mustBeAbsent: const {'thread_ts'},
        )!,
      ),
    );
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
      utf8.encode(jsonEncode({'program': 'read', 'place': 1, 'input': ''})),
    );
    final proposed = _fakeEntry(
      ActionProposedByAgentLoop.kind,
      assigned.id,
      proposedBody,
      trajectory: trajectoryId,
    );
    final proposedId = fakeEntryId(proposed.recorded);

    final entryIndex = EntryIndex();
    final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
      LogbookClient(harness.socketPath),
      decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
      entryOn: entryIndex.entryOn,
    );

    unawaited(
      runAirlockService(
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
        airlock: airlock,
        driversFor: (_) =>
            const (files: null, programs: null, web: null, model: null),
        proposalsEnabled: true,
        entryIndex: entryIndex,
        writeRejection: airlock.writeRejection,
        writeLogbookEntry: airlock.writeLogbookEntry,
        writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
        writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
        writeFileGrantOutcome: airlock.writeFileGrantOutcome,
        say: (_) {},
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
    final outcome = decodeOutcome(
      answer!.result,
      (json, field) => decodeReadResult(json, field),
    );
    // Decided for real (refused only for lack of a driver), not the
    // fail-closed "no rules or suit" rejection the old behaviour would
    // have already sent before the admitted entry arrived.
    expect(outcome, isA<NothingRan>());
    expect((outcome as NothingRan).why, isNot(contains('no rules or suit')));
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
    final proposedId = fakeEntryId(proposed.recorded);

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

    final entryIndex = EntryIndex();
    final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
      LogbookClient(harness.socketPath),
      decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
      entryOn: entryIndex.entryOn,
    );

    unawaited(
      runAirlockService(
        // No admitted entry ever arrives for this trajectory: its suit
        // is known, its rules never are, and then it closes.
        subscribe: () async* {
          yield assigned;
          yield proposed;
          yield const CaughtUp(null);
          await Future<void>.delayed(const Duration(milliseconds: 150));
          yield closed;
        },
        airlock: airlock,
        driversFor: (_) =>
            const (files: null, programs: null, web: null, model: null),
        proposalsEnabled: true,
        entryIndex: entryIndex,
        writeRejection: airlock.writeRejection,
        writeLogbookEntry: airlock.writeLogbookEntry,
        writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
        writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
        writeFileGrantOutcome: airlock.writeFileGrantOutcome,
        say: (_) {},
      ),
    );

    final early = await _awaitAnswer(
      harness,
      proposedId,
      timeout: const Duration(milliseconds: 80),
    );
    expect(early, isNull, reason: 'held, not yet answered before closure');

    final answer = await _awaitAnswer(harness, proposedId);
    expect(answer, isNotNull, reason: 'no answer after the trajectory closed');
    final outcome = decodeOutcome(
      answer!.result,
      (json, field) => decodeReadResult(json, field),
    );
    expect(outcome, isA<NothingRan>());
    expect((outcome as NothingRan).why, contains('closed'));
  });

  test(
    'a call-settings-chosen entry a MayChooseCallSettings row covers is '
    'allowed: written as an airlock-allowed-call-settings-choice entry '
    'naming the row/person/rules/settings, and onCallSettingsChosen '
    'fires with the trajectory and the same decision (task 128)',
    () async {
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

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );

      TrajectoryId? firedTrajectory;
      CallChoiceDecision? firedDecision;
      unawaited(
        runAirlockService(
          subscribe: () => LogbookReader(harness.readSocketPath!).subscribe(),
          airlock: airlock,
          driversFor: (_) =>
              const (files: null, programs: null, web: null, model: null),
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          onCallSettingsChosen: (trajectory, decision) {
            firedTrajectory = trajectory;
            firedDecision = decision;
          },
          say: (_) {},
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
        _entriesOfKind(
          harness.journalDir,
          AirlockRefusedCallSettingsChoice.kind,
        ),
        isEmpty,
      );

      await _awaitValue(() => firedTrajectory);
      expect(firedTrajectory, trajectoryId);
      expect(firedDecision!.allowed.row, RuleName.parse('nick-may-choose'));
    },
  );

  test(
    'a call-settings-chosen entry whose chooser resolves to no one on the '
    'rules version\'s people list is refused as ChooserIsOnNoList, writes '
    'no allowed choice, and never fires onCallSettingsChosen',
    () async {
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

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );

      var onCallSettingsChosenCalled = false;
      unawaited(
        runAirlockService(
          subscribe: () => LogbookReader(harness.readSocketPath!).subscribe(),
          airlock: airlock,
          driversFor: (_) =>
              const (files: null, programs: null, web: null, model: null),
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          onCallSettingsChosen: (trajectory, decision) {
            onCallSettingsChosenCalled = true;
          },
          say: (_) {},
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
        _entriesOfKind(
          harness.journalDir,
          AirlockAllowedCallSettingsChoice.kind,
        ),
        isEmpty,
      );
      expect(onCallSettingsChosenCalled, isFalse);
    },
  );

  test(
    'a call-settings-chosen entry whose chooser is on the people list, but '
    'whose rules version has no row covering the settings, is refused as '
    'NoRowLetsPersonChoose',
    () async {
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

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );

      unawaited(
        runAirlockService(
          subscribe: () => LogbookReader(harness.readSocketPath!).subscribe(),
          airlock: airlock,
          driversFor: (_) =>
              const (files: null, programs: null, web: null, model: null),
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          say: (_) {},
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
      expect(refused.reason, isA<NoRowLetsPersonChoose>());
      expect(
        (refused.reason as NoRowLetsPersonChoose).person,
        PersonName.parse(_callSettingsPerson),
      );
      expect(
        _entriesOfKind(
          harness.journalDir,
          AirlockAllowedCallSettingsChoice.kind,
        ),
        isEmpty,
      );
    },
  );

  test(
    'a call-settings-chosen entry read before any rules-version is '
    'refused as NoRulesEntry — the one judging branch that never calls '
    'choiceUnderRules at all, since there is no rules version to judge '
    'against',
    () async {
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

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );

      unawaited(
        runAirlockService(
          subscribe: () => Stream.fromIterable([
            admitted,
            assigned,
            choice,
            const CaughtUp(null),
          ]),
          airlock: airlock,
          driversFor: (_) =>
              const (files: null, programs: null, web: null, model: null),
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          say: (_) {},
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
    },
  );

  test(
    'a call-settings-chosen entry naming an event with no admission on '
    'record is skipped and logged, never judged, since the trajectory it '
    'is for can\'t be found',
    () async {
      final writer = LogbookWriter(harness.socketPath);
      await _admitAndAssign(
        writer,
        rulesVersion: _rulesVersionWithChooseCallSettingsRow(),
        seed: 'cs-unrelated-admission',
      );
      await writer.write(
        Kind.parse('call-settings-chosen')!,
        Uint8List.fromList(
          utf8.encode(
            jsonEncode(
              _fakeCallSettingsChosenBody(
                event: ObjectId.of(utf8.encode('cs-never-admitted')).hex,
              ),
            ),
          ),
        ),
      );

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );

      unawaited(
        runAirlockService(
          subscribe: () => LogbookReader(harness.readSocketPath!).subscribe(),
          airlock: airlock,
          driversFor: (_) =>
              const (files: null, programs: null, web: null, model: null),
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          say: (_) {},
        ),
      );

      await _awaitValue(() {
        final lines = _skippedEntryLines(harness.journalDir);
        return lines.isEmpty ? null : lines;
      });
      expect(
        _entriesOfKind(
          harness.journalDir,
          AirlockAllowedCallSettingsChoice.kind,
        ),
        isEmpty,
      );
      expect(
        _entriesOfKind(
          harness.journalDir,
          AirlockRefusedCallSettingsChoice.kind,
        ),
        isEmpty,
      );
    },
  );

  test(
    'a call-settings-chosen entry read again after its own '
    'airlock-allowed-call-settings-choice entry has already rebuilt '
    'judgedChoices (the backlog shape a restart reads) is skipped, not '
    're-judged — a fabricated echo entry pins the rebuild itself, rather '
    'than relying on the write\'s own content-addressing to mask a '
    're-judge that still happened',
    () async {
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

      final entryIndex = EntryIndex();
      final airlock = Airlock<TrajectoryMakeup, PlaceInTrajectory>(
        LogbookClient(harness.socketPath),
        decide: (trajectory, reach, rules) => const Allow.withNoPaths(by: null),
        entryOn: entryIndex.entryOn,
      );

      final sayLines = <String>[];
      unawaited(
        runAirlockService(
          // [choice] judged for real once, writing its own real allowed
          // entry; [echoAllowed] then rebuilds judgedChoices with
          // [choiceEntryId] in it (exactly as reading a prior run's own
          // decision off the backlog would); [choice] arriving again
          // after that must be skipped, not re-judged.
          subscribe: () => Stream.fromIterable([
            rulesVersion,
            admitted,
            assigned,
            choice,
            echoAllowed,
            choice,
            const CaughtUp(null),
          ]),
          airlock: airlock,
          driversFor: (_) =>
              const (files: null, programs: null, web: null, model: null),
          proposalsEnabled: true,
          entryIndex: entryIndex,
          writeRejection: airlock.writeRejection,
          writeLogbookEntry: airlock.writeLogbookEntry,
          writeFileGrantOutcome: airlock.writeFileGrantOutcome,
          writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
          writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
          say: sayLines.add,
        ),
      );

      await _awaitValue(() {
        final entries = _entriesOfKind(
          harness.journalDir,
          AirlockAllowedCallSettingsChoice.kind,
        );
        return entries.isEmpty ? null : entries.single;
      });
      // A moment for a buggy re-judge to land before asserting there
      // wasn't one.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(
        _entriesOfKind(
          harness.journalDir,
          AirlockAllowedCallSettingsChoice.kind,
        ),
        hasLength(1),
        reason:
            'this run only ever judged the choice for real once; the '
            'second delivery, after judgedChoices was rebuilt, must not '
            'have written a second decision',
      );
      expect(
        sayLines,
        anyElement(contains('already judged, skipping')),
        reason:
            'the second delivery of the same choice entry, after '
            'judgedChoices already named it, must hit the dedup branch '
            'and log it — not merely fail to write a second entry because '
            'the write happens to be content-addressed',
      );
    },
  );
}
