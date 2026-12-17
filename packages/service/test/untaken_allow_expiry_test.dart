import 'dart:async';
import 'dart:typed_data';

import 'package:is_agent_loop_entries/is_agent_loop_entries.dart'
    show ActionProposedByAgentLoop;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_flight_director_service/is_flight_director_service.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show Kind, SenderWritableKind;
import 'package:test/test.dart';

import 'fixtures.dart';

Never _notProposed(Object? _) => throw StateError('only a read is proposed');

/// Keeps every entry it is asked to send, and answers each with its id.
final class _RecordsSends implements SendsToTheLogbook {
  final sent = <({SenderWritableKind kind, ObjectId? previous})>[];

  @override
  Future<ObjectId> send(
    SenderWritableKind kind,
    Uint8List body, {
    ObjectId? previous,
  }) async {
    sent.add((kind: kind, previous: previous));
    return ObjectId.of(body);
  }
}

/// A backlog holding one trajectory, a read proposed on it, and the
/// flight director's decision on that read with nothing after it: by default an
/// allow whose `validUntil` has passed, what a restart reads when it
/// stopped before the allow's expiry. With [taken], a driver's take
/// extends the allow. A [ruling] that refuses makes it a deny instead.
({List<Entry> backlog, Entry decision}) _decidedRead({
  required bool taken,
  ReadRuling ruling = const GrantRead(by: null),
}) {
  final rulesVersion = rulesVersionEntry();
  final (entry: admitted, :trajectory, :mission, event: _) =
      admittedStartingTrajectory();
  final assigned = assignedEntry(trajectory, mission);
  final proposal = proposalEntry(assigned.id, trajectory);
  final allowed = switch (ProposalToDecide.read(proposal.recorded, (
    id: trajectory,
    suit: suitNumbered(1),
    post: null,
  ))) {
    final ProposalToDecide toDecide => toDecide.decided(
      agency: testAgency,
      validUntil: DateTime.utc(2000),
      blocked: const <BlockingEntry>{},
      modelDriverOf: (_) => null,
      onRead: (_) => ruling,
      onWrite: _notProposed,
      onRun: _notProposed,
      onWebRequests: _notProposed,
      onFetch: _notProposed,
      onModelCall: _notProposed,
      onPost: _notProposed,
    ),
    NotAProposalToDecide(:final why) => throw StateError(why),
  };
  final decision = logbookEntry(
    FlightDirectorDecisionOnAction.kind,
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
      if (taken) logbookEntry(Kind.take, decision.id, jsonBody('a take body')),
    ],
    decision: decision,
  );
}

/// Runs the service over [backlog] and stays subscribed, so an expiry it
/// arms is still read off its loop. Returns what it sent, once [settle]
/// has passed, and what it said.
Future<
  ({
    List<({SenderWritableKind kind, ObjectId? previous})> sent,
    List<String> said,
  })
>
_runOver(
  List<Entry> backlog, {
  required bool proposalsEnabled,
  Duration settle = const Duration(milliseconds: 200),
}) async {
  final sends = _RecordsSends();
  final writer = FlightDirectorEntryWriter(sends);
  final said = <String>[];
  final drain = StreamController<void>();
  final service = runFlightDirectorService(
    subscribe: () async* {
      yield* Stream.fromIterable(backlog);
      yield const CaughtUp(null);
      await Completer<void>().future;
    },
    writer: writer,
    proposalsEnabled: proposalsEnabled,
    entryIndex: EntryIndex(),
    writeRefusal: writer.writeRefusal,
    writeLogbookEntry: writer.writeLogbookEntry,
    writeOutcomeExtending: writer.writeOutcomeExtending,
    writeAllowedCallSettingsChoice: writer.writeAllowedCallSettingsChoice,
    writeRefusedCallSettingsChoice: writer.writeRefusedCallSettingsChoice,
    say: said.add,
    agency: testAgency,
    modelDriverOf: (_) => null,
    onRead: (_, _) => const GrantRead(by: null),
    onWrite: (_, _) => throw StateError('not proposed'),
    onRun: (_, _, _) => throw StateError('not proposed'),
    onWebRequests: (_, _) => throw StateError('not proposed'),
    onFetch: (_, _) => throw StateError('not proposed'),
    onModelCall: (_, _, _) => throw StateError('not proposed'),
    onPost: (_, _) => throw StateError('not proposed'),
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
            (kind: Kind.outcomeOfProposedAction, previous: decision.id),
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

    expect(sent, [(kind: Kind.outcomeOfProposedAction, previous: decision.id)]);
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
        if (entry.kind == ActionProposedByAgentLoop.kind)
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
    expect(sent, [(kind: Kind.outcomeOfProposedAction, previous: decision.id)]);
    expect(said, contains(contains('denied before a restart, answered now')));
  });
}
