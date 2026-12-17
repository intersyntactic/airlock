import 'dart:convert';
import 'dart:typed_data';

import 'package:is_action_vocabulary/is_action_vocabulary.dart';
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart';
import 'package:is_content_id/is_content_id.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart';
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show FileDriver, ModelDriver, ProgramDriver, WebDriver;
import 'package:is_file_request_vocabulary/is_file_request_vocabulary.dart';
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_flight_rules/is_flight_rules.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show DriverName;
import 'package:is_node_vocabulary/is_node_vocabulary.dart';
import 'package:is_node_vocabulary/testing.dart';
import 'package:is_program_request_vocabulary/is_program_request_vocabulary.dart';
import 'package:is_relative_path_vocabulary/is_relative_path_vocabulary.dart';
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show Suit;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

import 'fixtures.dart';

final suit = Suit.parse('suit-1')!;
final trajectory = idOf('started root');
final PlaceInTrajectory place = ProposedForAnIntent.at(3, 0, 1);
final until = DateTime.utc(2026, 12, 7, 12);
final makeup = AllowedByMakeup(admission: fixtureEntryId('the admission'));
final git = ProgramName.parse('git')!;
final binFolder = ProgramsFolder.parse('/usr/bin')!;
final modelDriver = ModelDriver.named(DriverName.parse('claude-code-driver')!)!;

/// [action] as the logbook stores the proposal.
Uint8List storedProposal(Action<Object> action) => utf8.encode(
  '${ActionProposedByAgentLoop.kind}\n-\n${action.proposal(at: place)}',
);

/// [decision] on [action]'s stored proposal, built through the public
/// factory.
FlightDirectorDecisionOnAction answering(
  Action<Object> action,
  Decision decision,
) => FlightDirectorDecisionOnAction.answering(
  storedProposal(action),
  trajectory: trajectory,
  place: place,
  decision: decision,
);

/// One decision of each case, each on the action it answers.
List<(String, FlightDirectorDecisionOnAction)> eachCase() {
  final read = RelativePath('a.dart');
  final notes = FileText(RelativePath('notes.txt'), 'text');
  final args = Args.parse(['status'])!;
  final changing = ChangingRequests.of([teamsPost('hi')])!;
  final fetch = WebFetch(teams, keep: BodyToKeep.text);
  final model = modelRequestOf(['You are terse.'], ['Say hi.']);
  final asRead = switch (ModelRequestAsRead.of(model.call, model.entries)) {
    final ModelRequestAsRead r => r,
    ModelRequestReadNotAsNamed(:final why) => throw StateError('$why'),
  };
  final endpoint = PostsUnderWebAddress(
    AddressPrefix.of(teams, PathPrefix.parse('/v3/conversations/c/')!),
  );
  final content = PostContent(text: PostText.parse('done')!);
  return [
    (
      'read',
      answering(
        ReadAction(read),
        AllowedRead.of(
          read,
          by: null,
          driver: FileDriver(suit),
          validUntil: until,
          reliedOn: const [],
        ),
      ),
    ),
    (
      'read bytes',
      answering(
        ReadBytesAction(read),
        AllowedReadBytes.of(
          read,
          by: byRow,
          driver: FileDriver(suit),
          validUntil: until,
          reliedOn: const [],
        ),
      ),
    ),
    (
      'write',
      answering(
        WriteAction(notes),
        AllowedWrite.of(
          notes,
          by: byRow,
          driver: FileDriver(suit),
          validUntil: until,
          reliedOn: [rules],
        ),
      ),
    ),
    (
      'run',
      answering(
        RunAction(git, args),
        AllowedRun.of(
          git,
          args,
          programsIn: binFolder,
          by: makeup,
          driver: ProgramDriver(suit),
          validUntil: until,
          reliedOn: const [],
        ),
      ),
    ),
    (
      'web requests',
      answering(
        MakeWebRequestsAction(changing),
        AllowedWebRequests.of(
          GrantedWebRequests.of([
            for (final request in changing.requests)
              (
                request: request,
                rule: const FollowsNoRedirect(),
                keeps: const KeepsWholeBody(),
                by: byRow,
              ),
          ])!,
          validUntil: until,
          reliedOn: const [],
        ),
      ),
    ),
    (
      'fetch',
      answering(
        FetchAction(fetch),
        AllowedFetch.of(
          GrantedFetch.of(
            fetch,
            const FollowsNoRedirect(),
            const KeepsWholeBody(),
            const AllowedByPerson(),
          )!,
          validUntil: until,
          reliedOn: const [],
        ),
      ),
    ),
    (
      'model call',
      answering(
        AskTheModelAction(model.call),
        AllowedModelCall.of(
          asRead,
          CallGoesAsStartingModel(sonnet, rules: rules),
          driver: modelDriver,
          validUntil: until,
          reliedOn: const [],
        ),
      ),
    ),
    (
      'post',
      answering(
        PostAction(content),
        AllowedPost.of(
          GrantToPostUnderWebAddress.of(
            endpoint,
            asSignIn: hart,
            drawn: [
              ProposedRequest.change(
                teams,
                method: ChangingMethod.post,
                path: conversation,
                body: RequestBody(teamsMessageOf('done'), ContentType.json),
                keep: BodyToKeep.text,
              ),
            ],
            readingRule: teamsReadingRule,
          )!,
          by: byRow,
          validUntil: until,
          reliedOn: const [],
        ),
      ),
    ),
    (
      'deny',
      answering(
        ReadAction(read),
        Deny.of(ReadAction(read), const RefusedByRules('no row'), const []),
      ),
    ),
  ];
}

void main() {
  group('a decision built through the factories', () {
    for (final (name, d) in eachCase()) {
      test('$name: reads back to the same bytes', () {
        final body = d.toEntryBody();
        expect(
          FlightDirectorDecisionEntry.readFromHistory(body).toEntryBody(),
          body,
        );
      });
    }

    test('names the proposal its stored bytes are, never an id passed in', () {
      final action = ReadAction(RelativePath('a.dart'));
      final d = answering(action, eachCase().first.$2.decision);
      expect(
        d.proposed,
        EntryId.parse(ObjectId.of(storedProposal(action)).hex),
      );
    });
  });

  test("a run's file is the folder and the program's name", () {
    final run = AllowedRun.of(
      git,
      Args.parse([])!,
      programsIn: binFolder,
      by: makeup,
      driver: ProgramDriver(suit),
      validUntil: until,
      reliedOn: const [],
    );
    expect(run.file.value, '/usr/bin/git');
    expect(run.file.isNamedFor(git), isTrue);
  });

  group('a refusal built from stored bytes', () {
    final stored = storedEntry(ActionProposedByAgentLoop.kind, '{}');
    final id = idOfStored(stored);
    for (final (name, refusal) in [
      (
        'not a proposal',
        FlightDirectorRefusalOfUndecidedEntry.notAProposal(stored, 'no step'),
      ),
      (
        'deciding failed',
        FlightDirectorRefusalOfUndecidedEntry.decidingFailed(stored),
      ),
      (
        'never decided',
        FlightDirectorRefusalOfUndecidedEntry.onTrajectoryNeverDecided(
          stored,
          TrajectoryNeverDecided.admissionUnreadable,
        ),
      ),
    ]) {
      test('$name: refuses the entry those bytes are, and reads back', () {
        expect(refusal.entry, id);
        expect(
          FlightDirectorDecisionEntry.readFromHistory(refusal.toEntryBody()),
          refusal,
        );
      });
    }
  });

  group('a driver reads an allow only within its wearing', () {
    final body = eachCase().first.$2.toEntryBody();

    test('the wearing it was decided for reads it', () {
      expect(
        FlightDirectorDecisionOnAction.readForDriver(
          body,
          SuitDriverWornBy.file(FileDriver(suit), wornBy: trajectory),
        ),
        isA<ForThisDriver>(),
      );
    });

    test('another wearing of the same suit does not', () {
      expect(
        FlightDirectorDecisionOnAction.readForDriver(
          body,
          SuitDriverWornBy.file(
            FileDriver(suit),
            wornBy: idOf('another started root'),
          ),
        ),
        isA<NotForThisWearing>().having(
          (n) => n.decidedFor,
          'decidedFor',
          trajectory,
        ),
      );
    });

    test('the web driver, which every suit shares, reads one on any '
        'trajectory', () {
      final fetch = eachCase().firstWhere((c) => c.$1 == 'fetch').$2;
      final onAnother = FlightDirectorDecisionOnAction.answering(
        storedProposal(FetchAction(WebFetch(teams, keep: BodyToKeep.text))),
        trajectory: idOf('another started root'),
        place: place,
        decision: fetch.decision,
      );
      expect(
        FlightDirectorDecisionOnAction.readForDriver(
          onAnother.toEntryBody(),
          const DriverSharedBySuits.web(WebDriver.web),
        ),
        isA<ForThisDriver>(),
      );
    });

    test('another driver skips it', () {
      expect(
        FlightDirectorDecisionOnAction.readForDriver(
          body,
          SuitDriverWornBy.file(
            FileDriver(Suit.parse('suit-2')!),
            wornBy: trajectory,
          ),
        ),
        isA<NotForThisDriver>(),
      );
    });
  });
}
