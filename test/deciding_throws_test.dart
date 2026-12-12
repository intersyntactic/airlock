import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:is_airlock/is_airlock.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show Kind;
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

Never _unexpected(TrajectoryId _, Reach _) =>
    throw StateError('only a read is proposed here');

void main() {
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
      }) async {},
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
