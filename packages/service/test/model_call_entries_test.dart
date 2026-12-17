// A model call is decided against the model-request and piece entries on
// its own trajectory's chain, as the logbook stamps them, and no other.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:is_account_vocabulary/is_account_vocabulary.dart' show Account;
import 'package:is_action_vocabulary/is_action_vocabulary.dart'
    show AskTheModelAction, ModelRequestEntryId;
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart'
    show
        ModelRequestFromPieces,
        ModelRequestPiece,
        ProposedForTheModelCall,
        TextFromPieces;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show ModelDriver;
import 'package:is_flight_director_service/is_flight_director_service.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show DriverName, SenderWritableKind;
import 'package:is_node_vocabulary/is_node_vocabulary.dart' show TrajectoryId;
import 'package:test/test.dart';

import 'fixtures.dart';

/// Keeps every decision it is asked to send, and answers each with its id.
final class _KeepsDecisions implements SendsToTheLogbook {
  final decisions = <Uint8List>[];

  @override
  Future<ObjectId> send(
    SenderWritableKind kind,
    Uint8List body, {
    ObjectId? previous,
  }) async {
    if (kind == FlightDirectorDecisionOnAction.kind) decisions.add(body);
    return ObjectId.of(body);
  }
}

final _modelDriver = ModelDriver.named(DriverName.parse('claude-a')!)!;

/// A piece entry holding [text] on [trajectory]'s chain, extending
/// [previous].
Entry _piece(String text, ObjectId previous, TrajectoryId trajectory) =>
    logbookEntry(
      ModelRequestPiece.kind,
      previous,
      jsonBody(ModelRequestPiece.of(text)!.toJson()),
      trajectory: trajectory,
    );

TextFromPieces _text(Entry piece, String text) => TextFromPieces.of(
  pieces: [piece.entryId],
  sha256: ObjectId.of(utf8.encode(text)),
)!;

/// What the flight director decided on a model call proposed on trajectory
/// A, whose request and pieces are on [requestOn]'s chain.
Future<FlightDirectorDecisionOnAction> _decidedWithRequestOn({
  required bool onItsOwnTrajectory,
}) async {
  final rules = rulesVersionEntry();
  final a = admittedStartingTrajectory(delivery: 'a');
  final b = admittedStartingTrajectory(delivery: 'b');
  final assignedA = assignedEntry(a.trajectory, a.mission);
  final assignedB = assignedEntry(
    b.trajectory,
    b.mission,
    suit: suitNumbered(2),
    loopUser: loopUserNumbered(2),
  );
  final (requestOn, previous) = onItsOwnTrajectory
      ? (a.trajectory, assignedA.id)
      : (b.trajectory, assignedB.id);
  final system = _piece('Be brief.', previous, requestOn);
  final asked = _piece('hello', system.id, requestOn);
  final request = logbookEntry(
    ModelRequestFromPieces.kind,
    asked.id,
    jsonBody(
      ModelRequestFromPieces(
        systemPrompt: _text(system, 'Be brief.'),
        request: _text(asked, 'hello'),
      ).toJson(),
    ),
    trajectory: requestOn,
  );
  final proposal = proposalEntry(
    assignedA.id,
    a.trajectory,
    action: AskTheModelAction(ModelRequestEntryId(request: request.entryId)),
    place: ProposedForTheModelCall.at(0),
  );

  final sends = _KeepsDecisions();
  final writer = FlightDirectorEntryWriter(sends);
  final drain = StreamController<void>();
  final service = runFlightDirectorService(
    subscribe: () async* {
      yield* Stream.fromIterable([
        rules,
        a.entry,
        b.entry,
        assignedA,
        assignedB,
        system,
        asked,
        request,
      ]);
      yield const CaughtUp(null);
      yield proposal;
      await Completer<void>().future;
    },
    writer: writer,
    proposalsEnabled: true,
    entryIndex: EntryIndex(),
    writeRefusal: writer.writeRefusal,
    writeLogbookEntry: writer.writeLogbookEntry,
    writeOutcomeExtending: writer.writeOutcomeExtending,
    writeAllowedCallSettingsChoice: writer.writeAllowedCallSettingsChoice,
    writeRefusedCallSettingsChoice: writer.writeRefusedCallSettingsChoice,
    say: (_) {},
    agency: testAgency,
    modelDriverOf: (_) => _modelDriver,
    onRead: (_, _) => throw StateError('not proposed'),
    onWrite: (_, _) => throw StateError('not proposed'),
    onRun: (_, _, _) => throw StateError('not proposed'),
    onWebRequests: (_, _) => throw StateError('not proposed'),
    onFetch: (_, _) => throw StateError('not proposed'),
    onModelCall: (_, _, entries) => GrantModelCall(
      CallGoesAsStartingModel(
        ModelAndAccount(
          account: Account.parse('nick-claude-team')!,
          model: ModelName.parse('claude-opus-5-5')!,
        ),
        rules: rules.entryId,
      ),
      entries: entries,
    ),
    onPost: (_, _) => throw StateError('not proposed'),
    drainOn: drain.stream,
  );
  await Future<void>.delayed(const Duration(milliseconds: 200));
  drain.add(null);
  await service;

  expect(sends.decisions, hasLength(1));
  return switch (FlightDirectorDecisionEntry.readFromHistory(
    sends.decisions.single,
  )) {
    final FlightDirectorDecisionOnAction decision => decision,
    FlightDirectorRefusalOfUndecidedEntry() => fail('refused undecided'),
  };
}

void main() {
  test('a model call is allowed with its own trajectory\'s request and '
      'pieces, listed as what its driver may read', () async {
    final decided = await _decidedWithRequestOn(onItsOwnTrajectory: true);

    expect(
      decided.decision,
      isA<AllowedModelCall>().having(
        (allow) => allow.request.reads,
        'reads',
        hasLength(3),
      ),
    );
  });

  test('a model call whose request is on another trajectory\'s chain is '
      'denied, naming the request as missing', () async {
    final decided = await _decidedWithRequestOn(onItsOwnTrajectory: false);

    expect(
      decided.decision,
      isA<Deny>().having(
        (deny) => deny.reason,
        'reason',
        isA<ModelRequestEntryMissing>(),
      ),
    );
  });
}
