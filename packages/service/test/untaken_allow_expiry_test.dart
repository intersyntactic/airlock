import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:is_flight_director_service/is_flight_director_service.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show Kind;
import 'package:is_shapes/is_shapes.dart' show TrajectoryId;
import 'package:test/test.dart';

import 'fake_ids.dart';

Entry _entry(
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

Uint8List _json(Object? value) =>
    Uint8List.fromList(utf8.encode(jsonEncode(value)));

Never _notProposed(Reach _) => throw StateError('only a read is proposed');

/// Keeps every entry it is asked to send, and answers each with its id.
final class _RecordsSends implements SendsToTheLogbook {
  final sent = <({String kind, ObjectId? previous})>[];

  @override
  Future<ObjectId> send(
    String kind,
    Uint8List body, {
    ObjectId? previous,
  }) async {
    sent.add((kind: kind, previous: previous));
    return ObjectId.of(body);
  }
}

/// A backlog holding one trajectory, a read proposed on it, and the
/// airlock's decision on that read with nothing after it: by default an
/// allow whose `validUntil` has passed, what a restart reads when it
/// stopped before the allow's expiry. With [taken], a driver's take
/// extends the allow. A [ruling] that refuses makes it a deny instead.
({List<Entry> backlog, Entry decision}) _decidedRead({
  required bool taken,
  ReadRuling ruling = const GrantRead(by: null),
}) {
  final rulesVersion = _entry(
    'rules-version',
    null,
    _json({
      'format': 'v1',
      'startingModel': {
        'signIn': 'nick-claude-team',
        'model': 'claude-opus-5-5',
      },
      'people': <String, Object?>{},
      'rules': <Object?>[],
    }),
  );
  final admitted = _entry(
    'event-admitted-to-mission',
    null,
    _json({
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
    }),
  );
  final trajectory = fakeTrajectoryId(admitted.recorded);
  final assigned = _entry(
    'users-assigned-to-trajectory',
    null,
    _json({
      'trajectory': trajectory.hex,
      'mission': fakeMissionId(admitted.recorded).hex,
      'loopUser': 'loop-1',
      'suit': 'suit-1',
    }),
    trajectory: trajectory,
  );
  final proposal = _entry(
    ActionProposedByAgentLoop.kind,
    assigned.id,
    _json({
      'program': 'read',
      'place': [0, 0, 0],
      'input': 'a.txt',
    }),
    trajectory: trajectory,
  );
  final allowed = switch (ProposalToDecide.read(proposal.recorded, (
    id: trajectory,
    suit: Suit.parse('suit-1')!,
    reply: null,
  ))) {
    final ProposalToDecide toDecide => toDecide.decided(
      validUntil: DateTime.utc(2000),
      blocked: const <BlockingEntry>{},
      modelDriverOf: (_) => null,
      onRead: (_) => ruling,
      onWrite: _notProposed,
      onStart: _notProposed,
      onWebRequests: _notProposed,
      onFetch: _notProposed,
      onModelCall: _notProposed,
      onReply: _notProposed,
    ),
    NotAProposalToDecide(:final why) => throw StateError(why),
  };
  final decision = _entry(
    AirlockDecisionOnAction.kind,
    null,
    allowed.toEntryBody(),
  );
  return (
    backlog: [
      rulesVersion,
      admitted,
      assigned,
      proposal,
      decision,
      if (taken) _entry('take', decision.id, _json('a take body')),
    ],
    decision: decision,
  );
}

/// Runs the service over [backlog] and stays subscribed, so an expiry it
/// arms is still read off its loop. Returns what it sent, once [settle]
/// has passed, and what it said.
Future<({List<({String kind, ObjectId? previous})> sent, List<String> said})>
_runOver(
  List<Entry> backlog, {
  required bool proposalsEnabled,
  Duration settle = const Duration(milliseconds: 200),
}) async {
  final sends = _RecordsSends();
  final airlock = Airlock(sends);
  final said = <String>[];
  final drain = StreamController<void>();
  final service = runAirlockService(
    subscribe: () async* {
      yield* Stream.fromIterable(backlog);
      yield const CaughtUp(null);
      await Completer<void>().future;
    },
    airlock: airlock,
    proposalsEnabled: proposalsEnabled,
    entryIndex: EntryIndex(),
    writeRefusal: airlock.writeRefusal,
    writeLogbookEntry: airlock.writeLogbookEntry,
    writeOutcomeExtending: airlock.writeOutcomeExtending,
    writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
    writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
    say: said.add,
    modelDriverOf: (_) => null,
    onRead: (_, _) => const GrantRead(by: null),
    onWrite: (_, _) => throw StateError('not proposed'),
    onStart: (_, _) => throw StateError('not proposed'),
    onWebRequests: (_, _) => throw StateError('not proposed'),
    onFetch: (_, _) => throw StateError('not proposed'),
    onModelCall: (_, _) => throw StateError('not proposed'),
    onReply: (_, _) => throw StateError('not proposed'),
    drainOn: drain.stream,
  );
  await Future<void>.delayed(settle);
  drain.add(null);
  await service;
  return (sent: sends.sent, said: said);
}

void main() {
  for (final proposalsEnabled in [true, false]) {
    group('a restart reading an allow whose validUntil has passed, with '
        'proposals ${proposalsEnabled ? 'enabled' : 'disabled'}', () {
      test(
        'expires it, extending the decision, when no driver took it',
        () async {
          final (:backlog, :decision) = _decidedRead(taken: false);

          final (:sent, :said) = await _runOver(
            backlog,
            proposalsEnabled: proposalsEnabled,
          );

          expect(sent, [
            (kind: outcomeOfProposedActionKind, previous: decision.id),
          ]);
          expect(
            said,
            contains(contains('no driver took it, answered as expired')),
          );
        },
      );

      test('leaves it to the driver that took it, writing nothing', () async {
        final (:backlog, decision: _) = _decidedRead(taken: true);

        final (:sent, :said) = await _runOver(
          backlog,
          proposalsEnabled: proposalsEnabled,
        );

        expect(sent, isEmpty);
        expect(
          said,
          proposalsEnabled
              ? contains(contains('taken by its driver'))
              : isNot(contains(contains('expired'))),
        );
      });
    });
  }

  test('a restart with proposals disabled answers a deny a crash left '
      'unanswered', () async {
    final (:backlog, :decision) = _decidedRead(
      taken: false,
      ruling: const Refuse(RefusedByRules('test')),
    );

    final (:sent, :said) = await _runOver(backlog, proposalsEnabled: false);

    expect(sent, [(kind: outcomeOfProposedActionKind, previous: decision.id)]);
    expect(said, contains(contains('denied before a restart, answered now')));
  });

  test('a restart with proposals enabled answers a deny whose proposal is '
      'on no live trajectory', () async {
    final (:backlog, :decision) = _decidedRead(
      taken: false,
      ruling: const Refuse(RefusedByRules('test')),
    );
    final offTrajectory = [
      for (final entry in backlog)
        if (entry.kind == Kind.parse(ActionProposedByAgentLoop.kind))
          Entry(
            id: entry.id,
            kind: entry.kind,
            previous: entry.previous,
            trajectory: null,
            recorded: entry.recorded,
          )
        else
          entry,
    ];

    final (:sent, :said) = await _runOver(
      offTrajectory,
      proposalsEnabled: true,
    );

    expect(said, contains(contains('on no live trajectory, skipping')));
    expect(sent, [(kind: outcomeOfProposedActionKind, previous: decision.id)]);
    expect(said, contains(contains('denied before a restart, answered now')));
  });
}
