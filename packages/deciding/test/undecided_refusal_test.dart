import 'dart:convert';
import 'dart:typed_data';

import 'package:is_action_vocabulary/is_action_vocabulary.dart';
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart';
import 'package:is_content_id/is_content_id.dart';
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show Driver, FileDriver, ModelDriver, ProgramDriver, WebDriver;
import 'package:is_flight_director_deciding/is_flight_director_deciding.dart';
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show DecisionBody, DenyHead, DriverName;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart'
    show readOutcomeOfProposedAction;
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show Agency, FileDriverUser, NumberedSuit, ProgramDriverUser;
import 'package:is_relative_path_vocabulary/is_relative_path_vocabulary.dart';
import 'package:is_node_vocabulary/is_node_vocabulary.dart';
import 'package:test/test.dart';

import 'fixtures.dart';

final agency = Agency.parse('hart')!;
final suit = NumberedSuit.of(agency, 1)!;
final record = (id: idOf('started root'), suit: suit, post: null);
final PlaceInTrajectory place = ProposedForAnIntent.at(3, 0, 1);

final aProposal = utf8.encode(
  '${ActionProposedByAgentLoop.kind}\n-\n'
  '${ReadAction(RelativePath('a.dart')).proposal(at: place)}',
);
final notAProposal = utf8.encode('other-kind\n-\n{}');

EntryId idOfStored(Uint8List stored) => EntryId.parse(ObjectId.of(stored).hex)!;

FlightDirectorRefusalOfUndecidedEntry unreadable() =>
    switch (ProposalToDecide.read(notAProposal, record)) {
      final NotAProposalToDecide not => not.refused(),
      ProposalToDecide() => fail('read as a proposal'),
    };

FlightDirectorRefusalOfUndecidedEntry decidingFailed() =>
    switch (ProposalToDecide.read(aProposal, record)) {
      final ProposalToDecide proposal => proposal.refusedAsDecidingFailed(),
      NotAProposalToDecide(:final why) => fail('not a proposal: $why'),
    };

/// Each way a refusal is made, with the entry it refuses, its JSON line
/// and its words for the model.
final cases =
    <
      (
        String,
        FlightDirectorRefusalOfUndecidedEntry Function(),
        Uint8List,
        String,
        String,
      )
    >[
      (
        'not a proposal',
        unreadable,
        notAProposal,
        '{"undecided":{"notAProposal":{"why":"not a proposal"}}}',
        'not a proposal',
      ),
      (
        'deciding failed',
        decidingFailed,
        aProposal,
        '{"undecided":"decidingFailed"}',
        'the flight director failed while deciding it',
      ),
      (
        'admission unreadable',
        () => FlightDirectorRefusalOfUndecidedEntry.onTrajectoryNeverDecided(
          aProposal,
          TrajectoryNeverDecided.admissionUnreadable,
        ),
        aProposal,
        '{"undecided":"admissionUnreadable"}',
        "its trajectory's admission could not be read",
      ),
      (
        'closed before rules and suit',
        () => FlightDirectorRefusalOfUndecidedEntry.onTrajectoryNeverDecided(
          notAProposal,
          TrajectoryNeverDecided.closedBeforeRulesAndSuit,
        ),
        notAProposal,
        '{"undecided":"closedBeforeRulesAndSuit"}',
        'its trajectory closed before it had rules and a suit',
      ),
    ];

/// Why [body] is refused as history; null when it reads.
String? whyNot(Uint8List body) {
  try {
    FlightDirectorDecisionEntry.readFromHistory(body);
    return null;
  } on FormatException catch (e) {
    return e.message;
  }
}

/// A deny-headed body on [aProposal] whose JSON line is [line].
Uint8List denyWith(String line) => DecisionBody(
  ObjectId.of(aProposal),
  DenyHead.deny,
  utf8.encode('$line\n'),
).encode();

void main() {
  for (final (name, make, stored, line, why) in cases) {
    group(name, () {
      test('is a deny head on the stored entry, then exactly its line', () {
        final refusal = make();
        expect(refusal.entry, idOfStored(stored));
        final body = DecisionBody.parse(refusal.toEntryBody())!;
        expect(body.head, same(DenyHead.deny));
        expect(body.proposal, ObjectId.of(stored));
        expect(utf8.decode(body.rest), '$line\n');
      });

      test('reads back from history as itself', () {
        final refusal = make();
        final back = FlightDirectorDecisionEntry.readFromHistory(
          refusal.toEntryBody(),
        );
        expect(back, refusal);
        expect(back.toEntryBody(), refusal.toEntryBody());
      });

      test('is nothing for any driver', () {
        for (final Driver driver in [
          FileDriver(FileDriverUser.of(suit)),
          ProgramDriver(ProgramDriverUser.of(suit)),
          WebDriver.web,
          ModelDriver.named(DriverName.parse('claude-code-driver')!)!,
        ]) {
          expect(
            FlightDirectorDecisionOnAction.readForDriver(
              make().toEntryBody(),
              driver,
            ),
            isA<NotForThisDriver>(),
          );
        }
      });

      test('its outcome answers the stored entry with nothing ran', () {
        final refusal = make();
        expect(refusal.why.why, why);
        final back = readOutcomeOfProposedAction(
          jsonEncode(refusal.outcomeToJson()),
        )!;
        expect(back.proposed, idOfStored(stored));
        expect(back.result, {'kind': 'nothingRan', 'why': why});
      });
    });
  }

  test("deciding failed reads the same id ProposalToDecide.read gives", () {
    final read = ProposalToDecide.read(aProposal, record);
    expect(decidingFailed().entry, read.id);
    expect(
      FlightDirectorRefusalOfUndecidedEntry.onTrajectoryNeverDecided(
        aProposal,
        TrajectoryNeverDecided.admissionUnreadable,
      ).entry,
      read.id,
    );
  });

  test('a refusal reads only under a deny head, holding nothing else', () {
    final allowHeaded = DecisionBody(
      ObjectId.of(aProposal),
      addressed,
      utf8.encode('{"undecided":"decidingFailed"}\n'),
    ).encode();
    for (final (body, refused) in [
      (allowHeaded, 'decided: a refusal under an allow head'),
      (
        denyWith('{"undecided":"decidingFailed","trajectory":"x"}'),
        'decided: carries a key not expected here',
      ),
      (denyWith('{"undecided":"remove"}'), 'decided.undecided: not a case'),
      (denyWith('{"undecided":null}'), 'decided.undecided: not an object'),
      (
        denyWith('{"undecided":{"decidingFailed":{}}}'),
        'decided.undecided.decidingFailed: carries no value, so is a bare '
            'word',
      ),
      (
        denyWith('{"undecided":"notAProposal"}'),
        'decided.undecided: not a case',
      ),
      (
        denyWith('{"undecided":{"notAProposal":{"why":"x","more":1}}}'),
        'decided.undecided.notAProposal: carries a key not expected here',
      ),
      (
        denyWith('{"undecided":{"notAProposal":{"why":1}}}'),
        'decided.undecided.notAProposal.why: not a string',
      ),
    ]) {
      expect(whyNot(body), refused);
    }
  });

  test('a refusal names no text it read', () {
    final body = denyWith('{"undecided":"<script>"}');
    expect(whyNot(body), 'decided.undecided: not a case');
  });
}
