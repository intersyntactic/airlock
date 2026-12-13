import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_airlock/is_airlock.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show Kind;
import 'package:is_shapes/is_shapes.dart' show EntryId, MissionId, TrajectoryId;
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart'
    show UserId;
import 'package:test/test.dart';

import 'fake_ids.dart';
import 'logbook_service_harness.dart';

/// The bytes of every entry the harness's logbook holds, in order — same
/// reading as the other test files, duplicated rather than shared since
/// each file's `main` owns its own fixtures.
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

ObjectId _written(WriteResult result) => switch (result) {
  Written(:final entry) || AlreadyRecorded(:final entry) => entry,
  WriteRefused(:final why) => throw StateError('refused: $why'),
  _ => throw StateError('not written: $result'),
};

final _rulesVersionJson = {
  'format': 'v1',
  'startingModel': {'signIn': 'nick-claude-team', 'model': 'claude-opus-5-5'},
  'people': <String, Object?>{},
  'rules': <Object?>[],
};

final _makeupJson = {
  'programsNetwork': 'noNetworkOfTheirOwn',
  'programsItMayRun': <String>['dart'],
  'programsItNeeds': <String>[],
  'givenTools': <Object?>[],
};

/// `loop-1`/`suit-1` are the only loop user and suit [harness] resolves to
/// a real uid (see `uidOf` below, which the logbook's own ownership check
/// compares against this process's real peer uid) — so, to open a second
/// trajectory at all, [_close] must free the first one's before
/// [_admitAndAssign] reuses them: the logbook refuses the same loop user
/// or suit while another open trajectory already holds either.
Future<(TrajectoryId, ObjectId, MissionId)> _admitAndAssign(
  LogbookWriter writer,
  String seed,
) async {
  // The operator writes a rules-version entry before the docking station
  // ever admits anything (is_docking_station_api 0.15.0's own doc on
  // readForTrajectoryFollowers): a TrajectoryStarts read before any
  // rules-version entry is unreadable. Harmless to write again per seed.
  await writer.write(
    Kind.parse('rules-version')!,
    Uint8List.fromList(utf8.encode(jsonEncode(_rulesVersionJson))),
  );

  const admittedKind = 'event-admitted-to-mission';
  final admittedBody = Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'decisionFormat': 2,
        'event': ObjectId.of(utf8.encode('fake event $seed')).hex,
        'by': 'rules',
        'translatedEvent': {
          'case': 'message-said',
          'addressInExternalSystem': 'fake:address-$seed',
        },
        'startsMission': true,
        'startsTrajectory': true,
        'trajectoryMakeup': _makeupJson,
        'startsTurn': true,
      }),
    ),
  );
  final admittedObject = Uint8List.fromList([
    ...utf8.encode('$admittedKind\n-\n'),
    ...admittedBody,
  ]);
  final trajectoryId = fakeTrajectoryId(admittedObject);
  final mission = fakeMissionId(admittedObject);
  await writer.write(Kind.parse(admittedKind)!, admittedBody);

  final assignedHash = _written(
    await writer.write(
      Kind.parse('users-assigned-to-trajectory')!,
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
    ),
  );
  return (trajectoryId, assignedHash, mission);
}

Future<(EntryId, TrajectoryId, MissionId)> _propose(
  LogbookWriter writer,
  String seed,
) async {
  final (trajectoryId, assignedHash, mission) = await _admitAndAssign(
    writer,
    seed,
  );
  final proposedBody = Uint8List.fromList(
    // [step, intent, action]: a place for an action the loop proposed.
    utf8.encode(
      jsonEncode({
        'program': 'start',
        'executable': 'dart',
        'place': [0, 0, 0],
        'input': {
          'args': [seed],
        },
      }),
    ),
  );
  // A proposal the logbook refused would never be answered, which reads
  // the same as a drained service not answering it.
  final kept = await writer.write(
    Kind.parse(ActionProposedByAgentLoop.kind)!,
    proposedBody,
    previous: assignedHash,
  );
  if (kept is! Written) fail('the proposal was not kept: $kept');
  final proposed = fakeEntryId(
    Uint8List.fromList([
      ...utf8.encode(
        '${ActionProposedByAgentLoop.kind}\n${assignedHash.hex}\n',
      ),
      ...proposedBody,
    ]),
  );
  return (proposed, trajectoryId, mission);
}

/// Frees `loop-1`/`suit-1` for [_admitAndAssign] to reuse on a second
/// trajectory.
Future<void> _close(
  LogbookWriter writer,
  TrajectoryId trajectoryId,
  MissionId mission,
) async {
  await writer.write(
    Kind.trajectoryClosed,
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
}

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

/// Sends every entry but an outcome to [_logbook]. An outcome fails as it
/// would with the logbook unreachable.
final class _OutcomesFail implements SendsToTheLogbook {
  const _OutcomesFail(this._logbook);

  final SendsToTheLogbook _logbook;

  @override
  Future<ObjectId> send(
    String kind,
    Uint8List body, {
    ObjectId? previous,
  }) async {
    if (kind == outcomeOfProposedActionKind) {
      throw const LogbookFailed('socket unreachable');
    }
    return _logbook.send(kind, body, previous: previous);
  }
}

/// Every ruling a refusal: a refused proposal is still answered with an
/// outcome, which is all draining needs to observe.
const _refused = Refuse(RefusedByRules('refused by this test'));

void main() {
  late LogbookServiceHarness harness;
  final realUid = int.parse(
    Process.runSync('id', ['-u']).stdout.toString().trim(),
  );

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
      ],
      withReadSocket: true,
      uidOf: (user) => switch (user) {
        'loop-1' => UserId.parse(realUid),
        'suit-1' => UserId.parse(realUid + 1),
        _ => null,
      },
    );
  });

  tearDown(() async {
    await harness.stop();
  });

  test('a drain signal stops new proposals from being considered, without '
      'disturbing one already answered', () async {
    final drain = StreamController<void>();
    final entryIndex = EntryIndex();
    final airlock = Airlock(
      LogbookClient(harness.socketPath),
      entryOn: entryIndex.entryOn,
    );

    final serviceDone = runAirlockService(
      subscribe: () =>
          LogbookReader(harness.readSocketPath!)
              .subscribe(kinds: kindsTheAirlockReads),
      airlock: airlock,
      driversFor: (_) =>
          const (files: null, programs: null, web: null, model: null),
      proposalsEnabled: true,
      entryIndex: entryIndex,
      writeRefusal: airlock.writeRefusal,
      writeLogbookEntry: airlock.writeLogbookEntry,
      writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
      writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
      writeOutcomeExtending: airlock.writeOutcomeExtending,
      say: (_) {},
      modelDriverOf: (_) => null,
      onRead: (_, _) => _refused,
      onWrite: (_, _) => _refused,
      onStart: (_, _) => _refused,
      onWebRequests: (_, _) => _refused,
      onFetch: (_, _) => _refused,
      onModelCall: (_, _) => _refused,
      onReply: (_, _) => _refused,
      drainOn: drain.stream,
    );

    final writer = LogbookWriter(harness.socketPath);
    final (before, beforeTrajectory, beforeMission) = await _propose(
      writer,
      'before',
    );
    final beforeAnswer = await _awaitAnswer(harness, before);
    expect(
      beforeAnswer,
      isNotNull,
      reason: 'a proposal before draining should still answer',
    );
    await _close(writer, beforeTrajectory, beforeMission);

    drain.add(null);
    await drain.close();
    await serviceDone.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('runAirlockService did not exit after draining'),
    );

    final (after, _, _) = await _propose(writer, 'after');
    final afterAnswer = await _awaitAnswer(
      harness,
      after,
      timeout: const Duration(milliseconds: 300),
    );
    expect(
      afterAnswer,
      isNull,
      reason: 'a proposal after draining should never be considered',
    );
  });

  test('a stop signal during a logbook outage ends the service, giving up '
      'the outcome write it was retrying', () async {
    final entryIndex = EntryIndex();
    final retrying = Completer<void>();
    final stop = Completer<void>();
    final airlock = Airlock(
      _OutcomesFail(LogbookClient(harness.socketPath)),
      entryOn: entryIndex.entryOn,
      // A backoff that never ends: only the stop can end the wait.
      sleep: (_) {
        if (!retrying.isCompleted) retrying.complete();
        return Completer<void>().future;
      },
      stopRequested: stop.future,
    );

    final serviceDone = runAirlockService(
      subscribe: () =>
          LogbookReader(harness.readSocketPath!)
              .subscribe(kinds: kindsTheAirlockReads),
      airlock: airlock,
      driversFor: (_) =>
          const (files: null, programs: null, web: null, model: null),
      proposalsEnabled: true,
      entryIndex: entryIndex,
      writeRefusal: airlock.writeRefusal,
      writeLogbookEntry: airlock.writeLogbookEntry,
      writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
      writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
      writeOutcomeExtending: airlock.writeOutcomeExtending,
      say: (_) {},
      modelDriverOf: (_) => null,
      onRead: (_, _) => _refused,
      onWrite: (_, _) => _refused,
      onStart: (_, _) => _refused,
      onWebRequests: (_, _) => _refused,
      onFetch: (_, _) => _refused,
      onModelCall: (_, _) => _refused,
      onReply: (_, _) => _refused,
      drainOn: stop.future.asStream(),
    );

    await _propose(LogbookWriter(harness.socketPath), 'outage');
    await retrying.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('the outcome write never retried'),
    );
    stop.complete();

    await expectLater(
      serviceDone.timeout(
        const Duration(seconds: 2),
        onTimeout: () => fail('runAirlockService did not stop while retrying'),
      ),
      throwsA(isA<StoppedBeforeTheLogbookAnswered>()),
    );
  });

  test('the logbook subscription ending cleanly ends the service, even with '
      'no drain signal (relay-4b\'s review: StreamGroup.merge never ends '
      'while drainOn\'s default is still open, leaving the service reading '
      'nothing forever instead of exiting for systemd to restart)', () async {
    final entryIndex = EntryIndex();
    final airlock = Airlock(
      LogbookClient(harness.socketPath),
      entryOn: entryIndex.entryOn,
    );
    // Never fires: proves the service doesn't need a drain signal to
    // notice its subscription has ended.
    final neverDrains = StreamController<void>();
    addTearDown(neverDrains.close);

    final serviceDone = runAirlockService(
      subscribe: () => Stream<Subscribed>.empty(),
      airlock: airlock,
      driversFor: (_) =>
          const (files: null, programs: null, web: null, model: null),
      proposalsEnabled: true,
      entryIndex: entryIndex,
      writeRefusal: airlock.writeRefusal,
      writeLogbookEntry: airlock.writeLogbookEntry,
      writeOutcomeExtending: airlock.writeOutcomeExtending,
      writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
      writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
      say: (_) {},
      modelDriverOf: (_) => null,
      onRead: (_, _) => _refused,
      onWrite: (_, _) => _refused,
      onStart: (_, _) => _refused,
      onWebRequests: (_, _) => _refused,
      onFetch: (_, _) => _refused,
      onModelCall: (_, _) => _refused,
      onReply: (_, _) => _refused,
      drainOn: neverDrains.stream,
    );

    await serviceDone.timeout(
      const Duration(seconds: 2),
      onTimeout: () =>
          fail('runAirlockService did not exit once its subscription ended'),
    );
  });
}
