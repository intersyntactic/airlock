import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_action_vocabulary/is_action_vocabulary.dart' show RunAction;
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart'
    show ActionProposedByAgentLoop;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_docking_station_entries/is_docking_station_entries.dart'
    show
        DockingStationEntryKind,
        OperatorName,
        TrajectoryClosedByOperator,
        encodeDecision;
import 'package:is_deck_chief_entries/is_deck_chief_entries.dart'
    show UsersAssignedToTrajectory;
import 'package:is_flight_director_service/is_flight_director_service.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show Kind, SenderWritableKind, UserId;
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show EntryId, MissionId, TrajectoryId;
import 'package:test/test.dart';

import 'fixtures.dart';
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

/// The one loop user and suit [harness] resolves to a real uid (see
/// `uidOf` below, which the logbook's own ownership check compares against
/// this process's real peer uid), so, to open a second trajectory at all,
/// [_close] must free the first one's before [_admitAndAssign] reuses them:
/// the logbook refuses the same loop user or suit while another open
/// trajectory already holds either.
Future<(TrajectoryId, ObjectId, MissionId)> _admitAndAssign(
  LogbookWriter writer,
  String seed,
) async {
  // The operator writes a rules-version entry before the docking station
  // ever admits anything: a TrajectoryStarts read before any rules-version
  // entry is unreadable. Harmless to write again per seed.
  final rules = rulesVersionEntry();
  await writer.write(DockingStationEntryKind.rulesVersion, rules.body);

  final (
    entry: admitted,
    :trajectory,
    :mission,
    event: _,
  ) = admittedStartingTrajectory(
    delivery: 'fake delivery $seed',
    address: 'teams:19:x;messageid=$seed',
  );
  _written(
    await writer.write(
      DockingStationEntryKind.eventAdmittedToMission,
      admitted.body,
    ),
  );

  final assigned = assignedEntry(trajectory, mission);
  final assignedHash = _written(
    await writer.write(UsersAssignedToTrajectory.kind, assigned.body),
  );
  return (trajectory, assignedHash, mission);
}

Future<(EntryId, TrajectoryId, MissionId)> _propose(
  LogbookWriter writer,
  String seed,
) async {
  final (trajectoryId, assignedHash, mission) = await _admitAndAssign(
    writer,
    seed,
  );
  final proposal = proposalEntry(
    assignedHash,
    trajectoryId,
    action: RunAction(ProgramName.parse('dart')!, Args.parse([seed])!),
  );
  // A proposal the logbook refused would never be answered, which reads
  // the same as a drained service not answering it.
  final kept = await writer.write(
    ActionProposedByAgentLoop.kind,
    proposal.body,
    previous: assignedHash,
  );
  if (kept is! Written) fail('the proposal was not kept: $kept');
  return (proposal.entryId, trajectoryId, mission);
}

/// Frees the loop user and suit for [_admitAndAssign] to reuse on a second
/// trajectory.
Future<void> _close(
  LogbookWriter writer,
  TrajectoryId trajectoryId,
  MissionId mission,
) async {
  final (kind, body) = encodeDecision(
    TrajectoryClosedByOperator(
      trajectory: trajectoryId,
      mission: mission,
      operator: OperatorName.parse('nick')!,
      reason: 'test',
    ),
  );
  _written(await writer.write(kind, body));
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
      final kind = Kind.outcomeOfProposedAction.name;
      if (!text.startsWith('$kind\n')) continue;
      final body = text.substring(text.indexOf('\n', kind.length + 1) + 1);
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
    SenderWritableKind kind,
    Uint8List body, {
    ObjectId? previous,
  }) async {
    if (kind == Kind.outcomeOfProposedAction) {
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
        'flight-director-decision-on-action',
        'outcome-of-proposed-action',
        'skipped-malformed-entry',
        'trajectory-closed',
      ],
      withReadSocket: true,
      uidOf: (user) => switch (user) {
        final u when u == loopUserNumbered(1).name => UserId.parse(realUid),
        final u when u == suitNumbered(1).name => UserId.parse(realUid + 1),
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
    final entryWriter = FlightDirectorEntryWriter(
      LogbookClient(harness.socketPath),
    );

    final serviceDone = runFlightDirectorService(
      subscribe: () =>
          LogbookReader(harness.readSocketPath!)
              .subscribe(kinds: kindsTheFlightDirectorReads),
      writer: entryWriter,
      proposalsEnabled: true,
      entryIndex: entryIndex,
      writeRefusal: entryWriter.writeRefusal,
      writeLogbookEntry: entryWriter.writeLogbookEntry,
      writeAllowedCallSettingsChoice:
          entryWriter.writeAllowedCallSettingsChoice,
      writeRefusedCallSettingsChoice:
          entryWriter.writeRefusedCallSettingsChoice,
      writeOutcomeExtending: entryWriter.writeOutcomeExtending,
      say: (_) {},
      agency: testAgency,
      modelDriverOf: (_) => null,
      onRead: (_, _) => _refused,
      onWrite: (_, _) => _refused,
      onRun: (_, _, _) => _refused,
      onWebRequests: (_, _) => _refused,
      onFetch: (_, _) => _refused,
      onModelCall: (_, _, _) => _refused,
      onPost: (_, _) => _refused,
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
      onTimeout: () =>
          fail('runFlightDirectorService did not exit after draining'),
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
    final writer = FlightDirectorEntryWriter(
      _OutcomesFail(LogbookClient(harness.socketPath)),
      // A backoff that never ends: only the stop can end the wait.
      sleep: (_) {
        if (!retrying.isCompleted) retrying.complete();
        return Completer<void>().future;
      },
      stopRequested: stop.future,
    );

    final serviceDone = runFlightDirectorService(
      subscribe: () =>
          LogbookReader(harness.readSocketPath!)
              .subscribe(kinds: kindsTheFlightDirectorReads),
      writer: writer,
      proposalsEnabled: true,
      entryIndex: entryIndex,
      writeRefusal: writer.writeRefusal,
      writeLogbookEntry: writer.writeLogbookEntry,
      writeAllowedCallSettingsChoice: writer.writeAllowedCallSettingsChoice,
      writeRefusedCallSettingsChoice: writer.writeRefusedCallSettingsChoice,
      writeOutcomeExtending: writer.writeOutcomeExtending,
      say: (_) {},
      agency: testAgency,
      modelDriverOf: (_) => null,
      onRead: (_, _) => _refused,
      onWrite: (_, _) => _refused,
      onRun: (_, _, _) => _refused,
      onWebRequests: (_, _) => _refused,
      onFetch: (_, _) => _refused,
      onModelCall: (_, _, _) => _refused,
      onPost: (_, _) => _refused,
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
        onTimeout: () =>
            fail('runFlightDirectorService did not stop while retrying'),
      ),
      throwsA(isA<StoppedBeforeTheLogbookAnswered>()),
    );
  });

  test('the logbook subscription ending cleanly ends the service, even with '
      'no drain signal (relay-4b\'s review: StreamGroup.merge never ends '
      'while drainOn\'s default is still open, leaving the service reading '
      'nothing forever instead of exiting for systemd to restart)', () async {
    final entryIndex = EntryIndex();
    final writer = FlightDirectorEntryWriter(LogbookClient(harness.socketPath));
    // Never fires: proves the service doesn't need a drain signal to
    // notice its subscription has ended.
    final neverDrains = StreamController<void>();
    addTearDown(neverDrains.close);

    final serviceDone = runFlightDirectorService(
      subscribe: () => Stream<Subscribed>.empty(),
      writer: writer,
      proposalsEnabled: true,
      entryIndex: entryIndex,
      writeRefusal: writer.writeRefusal,
      writeLogbookEntry: writer.writeLogbookEntry,
      writeOutcomeExtending: writer.writeOutcomeExtending,
      writeAllowedCallSettingsChoice: writer.writeAllowedCallSettingsChoice,
      writeRefusedCallSettingsChoice: writer.writeRefusedCallSettingsChoice,
      say: (_) {},
      agency: testAgency,
      modelDriverOf: (_) => null,
      onRead: (_, _) => _refused,
      onWrite: (_, _) => _refused,
      onRun: (_, _, _) => _refused,
      onWebRequests: (_, _) => _refused,
      onFetch: (_, _) => _refused,
      onModelCall: (_, _, _) => _refused,
      onPost: (_, _) => _refused,
      drainOn: neverDrains.stream,
    );

    await serviceDone.timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail(
        'runFlightDirectorService did not exit once its subscription ended',
      ),
    );
  });
}
