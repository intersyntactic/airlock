import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:is_action_vocabulary/is_action_vocabulary.dart' show ReadAction;
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart'
    show ProposedForAnIntent;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_flight_director_service/is_flight_director_service.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show
        RefusalWithoutDetail,
        RefusedTrajectoryClosed,
        RefusedWithoutDetail,
        SenderWritableKind,
        WriteRefusal;
import 'package:test/test.dart';

import 'fixtures.dart';

/// Sends nothing anywhere; a proposal refused while deciding never reaches
/// a write through it.
final class _SendsNowhere implements SendsToTheLogbook {
  @override
  Future<ObjectId> send(
    SenderWritableKind kind,
    Uint8List body, {
    ObjectId? previous,
  }) => throw StateError(
    'nothing should be sent through the flight director here',
  );
}

/// Refuses every decision with [refusal], and sends nothing else.
final class _RefusesDecisions implements SendsToTheLogbook {
  _RefusesDecisions(this.refusal);

  final WriteRefusal refusal;
  var decisions = 0;

  @override
  Future<ObjectId> send(
    SenderWritableKind kind,
    Uint8List body, {
    ObjectId? previous,
  }) {
    if (kind != FlightDirectorDecisionOnAction.kind) {
      throw StateError('only decisions are sent here, not $kind');
    }
    decisions++;
    throw LogbookRefused(refusal);
  }
}

Never _unexpected(Object? _, Object? _) =>
    throw StateError('only a read is proposed here');

Never _unexpectedOfThree(Object? _, Object? _, Object? _) =>
    throw StateError('only a read is proposed here');

/// A rules version, one trajectory admitted and assigned, and a read
/// proposed on it, as the service reads them.
({List<Entry> backlog, Entry proposal}) _oneProposal() {
  final rulesVersion = rulesVersionEntry();
  final (entry: admitted, :trajectory, :mission, event: _) =
      admittedStartingTrajectory();
  final assigned = assignedEntry(trajectory, mission);
  final proposal = proposalEntry(assigned.id, trajectory);
  return (backlog: [rulesVersion, admitted, assigned], proposal: proposal);
}

/// Runs the service over [_oneProposal] with its decisions sent to
/// [sends] and the read granted, until it writes one refusal; returns it.
/// Fails if the service stops first.
Future<FlightDirectorRefusalOfUndecidedEntry> _refusalWhenDecisionIsRefused(
  SendsToTheLogbook sends, {
  DateTime Function()? now,
}) async {
  final (:backlog, :proposal) = _oneProposal();
  final refused = Completer<FlightDirectorRefusalOfUndecidedEntry>();
  final drain = StreamController<void>();
  final entryIndex = EntryIndex();
  final service = runFlightDirectorService(
    subscribe: () async* {
      yield* Stream.fromIterable(backlog);
      yield const CaughtUp(null);
      yield proposal;
    },
    writer: FlightDirectorEntryWriter(sends),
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
    agency: testAgency,
    modelDriverOf: (_) => null,
    onRead: (_, _) => const GrantRead(by: null),
    onWrite: _unexpected,
    onRun: _unexpectedOfThree,
    onWebRequests: _unexpected,
    onFetch: _unexpected,
    onModelCall: _unexpectedOfThree,
    onPost: _unexpected,
    drainOn: drain.stream,
    now: now ?? DateTime.now,
  );
  final refusal = await Future.any([
    refused.future,
    service.then<FlightDirectorRefusalOfUndecidedEntry>(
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
    final rulesVersion = rulesVersionEntry();
    final (entry: admitted, :trajectory, :mission, event: _) =
        admittedStartingTrajectory();
    final assigned = assignedEntry(trajectory, mission);
    final first = proposalEntry(
      assigned.id,
      trajectory,
      action: ReadAction(RelativePath.parse('first.txt')!),
    );
    final second = proposalEntry(
      first.id,
      trajectory,
      action: ReadAction(RelativePath.parse('second.txt')!),
      place: ProposedForAnIntent.at(0, 0, 1),
    );

    final refused = <FlightDirectorRefusalOfUndecidedEntry>[];
    final said = <String>[];
    final bothRefused = Completer<void>();
    final drain = StreamController<void>();
    final entryIndex = EntryIndex();

    final service = runFlightDirectorService(
      subscribe: () async* {
        yield rulesVersion;
        yield admitted;
        yield assigned;
        yield const CaughtUp(null);
        yield first;
        yield second;
      },
      writer: FlightDirectorEntryWriter(_SendsNowhere()),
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
      agency: testAgency,
      modelDriverOf: (_) => null,
      onRead: (_, _) => throw StateError('a ruling broke'),
      onWrite: _unexpected,
      onRun: _unexpectedOfThree,
      onWebRequests: _unexpected,
      onFetch: _unexpected,
      onModelCall: _unexpectedOfThree,
      onPost: _unexpected,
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
