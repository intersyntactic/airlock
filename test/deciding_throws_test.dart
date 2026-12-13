import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:is_airlock/is_airlock.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart'
    show
        Kind,
        RefusalWithoutDetail,
        RefusedTrajectoryClosed,
        RefusedWithoutDetail,
        WriteRefusal;
import 'package:is_shapes/is_shapes.dart' show TrajectoryId;
import 'package:test/test.dart';

import 'fake_ids.dart';

Entry _entry(
  String kind,
  ObjectId? previous,
  Object? body, {
  TrajectoryId? trajectory,
}) {
  final recorded = Uint8List.fromList([
    ...utf8.encode('$kind\n${previous?.hex ?? '-'}\n'),
    ...utf8.encode(jsonEncode(body)),
  ]);
  return Entry(
    id: ObjectId.of(recorded),
    kind: Kind.parse(kind)!,
    previous: previous,
    trajectory: trajectory,
    recorded: recorded,
  );
}

/// Sends nothing anywhere; a proposal refused while deciding never reaches
/// a write through it.
final class _SendsNowhere implements SendsToTheLogbook {
  @override
  Future<ObjectId> send(String kind, Uint8List body, {ObjectId? previous}) =>
      throw StateError('nothing should be sent through the airlock here');
}

/// Refuses every decision with [refusal], and sends nothing else.
final class _RefusesDecisions implements SendsToTheLogbook {
  _RefusesDecisions(this.refusal);

  final WriteRefusal refusal;
  var decisions = 0;

  @override
  Future<ObjectId> send(String kind, Uint8List body, {ObjectId? previous}) {
    if (kind != AirlockDecisionOnAction.kind) {
      throw StateError('only decisions are sent here, not $kind');
    }
    decisions++;
    throw LogbookRefused(refusal);
  }
}

Never _unexpected(TrajectoryId _, Reach _) =>
    throw StateError('only a read is proposed here');

/// A rules version, one trajectory admitted and assigned, and a read
/// proposed on it, as the service reads them.
({List<Entry> backlog, Entry proposal}) _oneProposal() {
  final rulesVersion = _entry('rules-version', null, {
    'format': 'v1',
    'startingModel': {'signIn': 'nick-claude-team', 'model': 'claude-opus-5-5'},
    'people': <String, Object?>{},
    'rules': <Object?>[],
  });
  final admitted = _entry('event-admitted-to-mission', null, {
    'decisionFormat': 2,
    'event': ObjectId.of(utf8.encode('fake event')).hex,
    'by': 'rules',
    'translatedEvent': {
      'case': 'message-said',
      'addressInExternalSystem': 'fake:address',
    },
    'startsMission': true,
    'startsTrajectory': true,
    'trajectoryMakeup': {
      'programsNetwork': 'noNetworkOfTheirOwn',
      'programsItMayRun': <String>['dart'],
      'programsItNeeds': <String>[],
      'givenTools': <Object?>[],
    },
    'startsTurn': true,
  });
  final trajectory = fakeTrajectoryId(admitted.recorded);
  final assigned = _entry('users-assigned-to-trajectory', null, {
    'trajectory': trajectory.hex,
    'mission': fakeMissionId(admitted.recorded).hex,
    'loopUser': 'loop-1',
    'suit': 'suit-1',
  }, trajectory: trajectory);
  final proposal = _entry(ActionProposedByAgentLoop.kind, assigned.id, {
    'program': 'read',
    'place': [0, 0, 0],
    'input': 'a.txt',
  }, trajectory: trajectory);
  return (backlog: [rulesVersion, admitted, assigned], proposal: proposal);
}

/// Runs the service over [_oneProposal] with its decisions sent to
/// [sends] and the read granted, until it writes one refusal; returns it.
/// Fails if the service stops first.
Future<AirlockRefusalOfUndecidedEntry> _refusalWhenDecisionIsRefused(
  SendsToTheLogbook sends, {
  DateTime Function()? now,
}) async {
  final (:backlog, :proposal) = _oneProposal();
  final refused = Completer<AirlockRefusalOfUndecidedEntry>();
  final drain = StreamController<void>();
  final entryIndex = EntryIndex();
  final service = runAirlockService(
    subscribe: () async* {
      yield* Stream.fromIterable(backlog);
      yield const CaughtUp(null);
      yield proposal;
    },
    airlock: Airlock(sends, entryOn: entryIndex.entryOn),
    driversFor: (_) => (files: null, programs: null, web: null, model: null),
    proposalsEnabled: true,
    entryIndex: entryIndex,
    writeRefusal: (refusal) async => refused.complete(refusal),
    writeLogbookEntry: (_) async {},
    writeOutcomeExtending: ({
      required proposed,
      required extending,
      required result,
    }) async => true,
    say: (_) {},
    writeAllowedCallSettingsChoice: (_) =>
        throw StateError('no call settings are chosen here'),
    writeRefusedCallSettingsChoice: (_) async {},
    modelDriverOf: (_) => null,
    onRead: (_, _) => const GrantRead(by: null),
    onWrite: _unexpected,
    onStart: _unexpected,
    onWebRequests: _unexpected,
    onFetch: _unexpected,
    onModelCall: _unexpected,
    onReply: _unexpected,
    drainOn: drain.stream,
    now: now ?? DateTime.now,
  );
  final refusal = await Future.any([
    refused.future,
    service.then<AirlockRefusalOfUndecidedEntry>(
      (_) => fail('the service stopped before refusing'),
    ),
  ]).timeout(const Duration(seconds: 5));
  drain.add(null);
  await service.timeout(const Duration(seconds: 5));
  expect(refusal.entry, proposal.entryId);
  return refusal;
}

void main() {
  test('a decision whose bytes the logbook refuses is answered by a '
      'refusal, never decided again by a restart', () async {
    final sends = _RefusesDecisions(
      const RefusedWithoutDetail(RefusalWithoutDetail.tooLarge),
    );
    final refusal = await _refusalWhenDecisionIsRefused(sends);
    expect(refusal.why, isA<DecidingFailed>());
    expect(sends.decisions, 1);
  });

  test('an allow refused on a closed trajectory, whose deny then throws in '
      'deciding, is refused instead of stopping the service', () async {
    var clockReads = 0;
    final sends = _RefusesDecisions(
      RefusedTrajectoryClosed(ObjectId.of(utf8.encode('a trajectory'))),
    );
    final refusal = await _refusalWhenDecisionIsRefused(
      sends,
      // The first deciding reads the clock once; the deny's is the second.
      now: () => ++clockReads == 1
          ? DateTime.now()
          : throw StateError('the clock broke'),
    );
    expect(refusal.why, isA<DecidingFailed>());
    expect(sends.decisions, 1, reason: 'the deny was never drawn');
  });

  test('a proposal whose deciding throws is refused, and the service goes '
      'on to the next proposal instead of stopping', () async {
    final rulesVersion = _entry('rules-version', null, {
      'format': 'v1',
      'startingModel': {
        'signIn': 'nick-claude-team',
        'model': 'claude-opus-5-5',
      },
      'people': <String, Object?>{},
      'rules': <Object?>[],
    });
    final admitted = _entry('event-admitted-to-mission', null, {
      'decisionFormat': 2,
      'event': ObjectId.of(utf8.encode('fake event')).hex,
      'by': 'rules',
      'translatedEvent': {
        'case': 'message-said',
        'addressInExternalSystem': 'fake:address',
      },
      'startsMission': true,
      'startsTrajectory': true,
      'trajectoryMakeup': {
        'programsNetwork': 'noNetworkOfTheirOwn',
        'programsItMayRun': <String>['dart'],
        'programsItNeeds': <String>[],
        'givenTools': <Object?>[],
      },
      'startsTurn': true,
    });
    final trajectory = fakeTrajectoryId(admitted.recorded);
    final assigned = _entry('users-assigned-to-trajectory', null, {
      'trajectory': trajectory.hex,
      'mission': fakeMissionId(admitted.recorded).hex,
      'loopUser': 'loop-1',
      'suit': 'suit-1',
    }, trajectory: trajectory);
    final first = _entry(ActionProposedByAgentLoop.kind, assigned.id, {
      'program': 'read',
      'place': [0, 0, 0],
      'input': 'first.txt',
    }, trajectory: trajectory);
    final second = _entry(ActionProposedByAgentLoop.kind, first.id, {
      'program': 'read',
      'place': [0, 0, 1],
      'input': 'second.txt',
    }, trajectory: trajectory);

    final refused = <AirlockRefusalOfUndecidedEntry>[];
    final said = <String>[];
    final bothRefused = Completer<void>();
    final drain = StreamController<void>();
    final entryIndex = EntryIndex();

    final service = runAirlockService(
      subscribe: () async* {
        yield rulesVersion;
        yield admitted;
        yield assigned;
        yield const CaughtUp(null);
        yield first;
        yield second;
      },
      airlock: Airlock(_SendsNowhere(), entryOn: entryIndex.entryOn),
      driversFor: (_) => (files: null, programs: null, web: null, model: null),
      proposalsEnabled: true,
      entryIndex: entryIndex,
      writeRefusal: (refusal) async {
        refused.add(refusal);
        if (refused.length == 2) bothRefused.complete();
      },
      writeLogbookEntry: (_) async {},
      writeOutcomeExtending: ({
        required proposed,
        required extending,
        required result,
      }) async => true,
      say: said.add,
      writeAllowedCallSettingsChoice: (_) =>
          throw StateError('no call settings are chosen here'),
      writeRefusedCallSettingsChoice: (_) async {},
      modelDriverOf: (_) => null,
      onRead: (_, _) => throw StateError('a ruling broke'),
      onWrite: _unexpected,
      onStart: _unexpected,
      onWebRequests: _unexpected,
      onFetch: _unexpected,
      onModelCall: _unexpected,
      onReply: _unexpected,
      drainOn: drain.stream,
    );

    await bothRefused.future.timeout(const Duration(seconds: 5));
    expect(refused.map((r) => r.entry), [first.entryId, second.entryId]);
    expect(refused.map((r) => r.why), everyElement(isA<DecidingFailed>()));
    // What threw goes to the service's own log, never into the answer the
    // loop reads.
    expect(refused.first.why.why, isNot(contains('a ruling broke')));
    expect(said, contains(contains('a ruling broke')));

    drain.add(null);
    await service.timeout(const Duration(seconds: 5));
  });
}
