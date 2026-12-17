import 'dart:convert';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart';
import 'package:is_action_vocabulary/is_action_vocabulary.dart';
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart';
import 'package:is_content_id/is_content_id.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart';
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show
        Driver,
        FileDriver,
        ModelDriver,
        ProgramDriver,
        WebDriver,
        fileDriverOf,
        programDriverOf;
import 'package:is_file_request_vocabulary/is_file_request_vocabulary.dart';
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_flight_rules/is_flight_rules.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show
        AllowHead,
        DecisionBody,
        DecisionHead,
        DenyHead,
        DriverName,
        Kind,
        SenderWritableKind;
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show Suit;
import 'package:is_program_request_vocabulary/is_program_request_vocabulary.dart';
import 'package:is_relative_path_vocabulary/is_relative_path_vocabulary.dart';
import 'package:is_node_vocabulary/is_node_vocabulary.dart';
import 'package:is_node_vocabulary/testing.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:test/test.dart';

import 'fixtures.dart';

final suit = Suit.parse('suit-1')!;
final otherSuit = Suit.parse('suit-2')!;
final trajectoryId = idOf('started root');
final PlaceInTrajectory place = ProposedForAnIntent.at(3, 0, 1);
final until = DateTime.utc(2026, 12, 7, 12);
final admission = fixtureEntryId('the admission');
final makeup = AllowedByMakeup(admission: admission);

/// The folder every granted run in these tests starts its program from.
final binFolder = ProgramsFolder.parse('/usr/bin')!;

/// The file a granted run of `git` starts.
final gitFile = AbsoluteProgramPath.parse('/usr/bin/git')!;
final claudeCodeDriver = DriverName.parse('claude-code-driver')!;

final notes = FileText(RelativePath('notes.txt'), 'the secret text');
final git = ProgramName.parse('git')!;
final downloads = Origin.parse('https://downloads.example')!;
final modelEntries = modelRequestOf(['You are terse.'], ['Say hi.', ' Now.']);
final modelCall = modelEntries.call;
final modelRead = switch (ModelRequestAsRead.of(
  modelCall,
  modelEntries.entries,
)) {
  final ModelRequestAsRead read => read,
  ModelRequestReadNotAsNamed(:final why) => throw StateError('$why'),
};

/// Why [call]'s [entries] are not as named; a test failure when they are.
ModelRequestNotAsNamed notAsNamed(
  ModelRequestEntryId call,
  Iterable<Uint8List> entries,
) => switch (ModelRequestAsRead.of(call, entries)) {
  ModelRequestReadNotAsNamed(:final why) => why,
  ModelRequestAsRead() => fail('read as named'),
};

/// One refusal of each kind: a request missing, of another kind, or
/// unreadable; a piece missing; and a text not matching its hash.
List<ModelRequestNotAsNamed> modelRequestRefusals() {
  final system = pieceSaying('You are terse.');
  final hi = pieceSaying('Say hi.');
  ModelRequestNotAsNamed refused(
    ({ModelRequestEntryId call, Uint8List request}) named,
    List<Uint8List> pieces,
  ) => notAsNamed(named.call, [named.request, ...pieces]);
  ({ModelRequestEntryId call, Uint8List request}) naming({
    String requestText = 'Say hi.',
    SenderWritableKind? kind,
  }) => requestNaming(
    systemPrompt: [system],
    systemPromptText: 'You are terse.',
    request: [hi],
    requestText: requestText,
    kind: kind,
  );
  final unreadable = storedEntry(ModelRequestFromPieces.kind, '[]');
  return [
    notAsNamed(naming().call, [system, hi]),
    refused(naming(kind: Kind.parse('other')!), [system, hi]),
    refused((
      call: ModelRequestEntryId(request: idOfStored(unreadable)),
      request: unreadable,
    ), []),
    refused(naming(), [system]),
    refused(naming(requestText: 'Say bye.'), [system, hi]),
  ];
}

final content = PostContent(text: PostText.parse('done')!);

final teamsEndpoint = PostsUnderWebAddress(
  AddressPrefix.of(teams, PathPrefix.parse('/v3/conversations/c/')!),
);
final slackEndpoint = PostsWithPinnedBodyFields.at(
  origin: Origin.parse('https://slack.com')!,
  path: WebPath.parse('/api/chat.postMessage')!,
  pinned: PinnedBodyFields.pinning({
    BodyFieldName.parse('channel')!: 'C123',
  }, textField: BodyFieldName.parse('text')!)!,
)!;

/// Draws one Teams message of the post's text.
final class _TeamsWriter implements WritesPostRequests<PostsUnderWebAddress> {
  @override
  List<ProposedRequest> draw(
    PostsUnderWebAddress to,
    TrajectoryId trajectory,
    PostContent content,
  ) => [
    ProposedRequest.change(
      teams,
      method: ChangingMethod.post,
      path: conversation,
      body: RequestBody(teamsMessageOf(content.text.value), ContentType.json),
      keep: BodyToKeep.text,
    ),
  ];

  @override
  CreationReadingRule get readingRule => teamsReadingRule;
}

/// Draws the post's text as one Slack message.
final class _SlackWriter implements WritesPinnedBodyPostRequests {
  @override
  Set<({Origin origin, WebPath path})> get addresses => {
    (origin: slackEndpoint.origin, path: slackEndpoint.path),
  };

  @override
  List<PostText> draw(
    PostsWithPinnedBodyFields to,
    TrajectoryId trajectory,
    PostContent content,
  ) => [content.text];

  @override
  CreationReadingRule get readingRule => slackReadingRule;
}

final toTeams = UnderWebAddressWithWriter(teamsEndpoint, _TeamsWriter());
final toSlack = PinnedBodyWithWriter(slackEndpoint, _SlackWriter());

/// [action] as the logbook stores the proposal.
Uint8List stored(Action<Object> action) => utf8.encode(
  '${ActionProposedByAgentLoop.kind}\n-\n${action.proposal(at: place)}',
);

/// [action] read as a proposal on this test's trajectory, posting to
/// [post].
ProposalToDecide proposalOf(
  Action<Object> action, {
  PostEndpointWithWriter? post,
  Suit? on,
}) => switch (ProposalToDecide.read(stored(action), (
  id: trajectoryId,
  suit: on ?? suit,
  post: post,
))) {
  final ProposalToDecide proposal => proposal,
  NotAProposalToDecide(:final why) => fail('not a proposal: $why'),
};

/// The model driver for the one sign-in this test deploys one for.
ModelDriver? modelDrivers(ModelSignInName signIn) =>
    signIn.name == 'nick-claude-team'
    ? ModelDriver.named(claudeCodeDriver)
    : null;

/// [proposal] decided with every callback granting, unless given.
FlightDirectorDecisionOnAction decide(
  ProposalToDecide proposal, {
  Blocked? blocked,
  ReadRuling? read,
  RunRuling? run,
  WebRequestsRuling? web,
  FetchRuling? fetch,
  ModelCallRuling? model,
  ModelDriver? Function(ModelSignInName signIn)? modelDriverOf,
}) => proposal.decided(
  validUntil: until,
  blocked: blocked ?? {},
  modelDriverOf: modelDriverOf ?? modelDrivers,
  onRead: (_) => read ?? const GrantRead(by: null),
  onWrite: (_) => GrantWrite(by: byRow),
  onRun: (_) => run ?? GrantRun(by: makeup, programsIn: binFolder),
  onWebRequests: (_) =>
      web ??
      GrantWebRequests(
        ruleFor: (_) => (
          rule: const FollowsNoRedirect(),
          keeps: const KeepsWholeBody(),
          by: byRow,
        ),
      ),
  onFetch: (_) =>
      fetch ??
      const GrantFetch(
        rule: FollowsNoRedirect(),
        keeps: KeepsWholeBody(),
        by: AllowedByPerson(),
      ),
  onModelCall: (_) =>
      model ??
      GrantModelCall(
        CallGoesAsStartingModel(sonnet, rules: rules),
        entries: EntriesReadFromTrajectory(trajectoryId, modelEntries.entries),
      ),
  onPost: (_) => GrantPost(signIn: hart, by: byRow),
);

/// One proposal of each case.
List<ProposalToDecide> eachCase() => [
  proposalOf(ReadAction(RelativePath('a.dart'))),
  proposalOf(ReadBytesAction(RelativePath('a.docx'))),
  proposalOf(WriteAction(notes)),
  proposalOf(RunAction(git, Args.parse(['status'])!)),
  proposalOf(MakeWebRequestsAction(ChangingRequests.of([teamsPost('hi')])!)),
  proposalOf(FetchAction(WebFetch(teams, keep: BodyToKeep.text))),
  proposalOf(AskTheModelAction(modelCall)),
  proposalOf(PostAction(content), post: toTeams),
  proposalOf(PostAction(content), post: toSlack),
];

/// [body] read back as the flight director's history reads it, which must be a
/// decision on a proposal.
FlightDirectorDecisionOnAction historyOf(Uint8List body) =>
    switch (FlightDirectorDecisionEntry.readFromHistory(body)) {
      final FlightDirectorDecisionOnAction d => d,
      FlightDirectorRefusalOfUndecidedEntry() => fail(
        'a refusal, not a decision',
      ),
    };

/// [d] read back from its own entry body, as the flight director's history reads it.
FlightDirectorDecisionOnAction throughBody(FlightDirectorDecisionOnAction d) =>
    historyOf(d.toEntryBody());

/// Why [body] is refused; null when it reads.
String? whyNot(Uint8List body) {
  try {
    FlightDirectorDecisionEntry.readFromHistory(body);
    return null;
  } on FormatException catch (e) {
    return e.message;
  }
}

/// [d]'s body with its JSON line's `decision` replaced by [decision], and
/// its head's driver by [driver] when given.
Uint8List rewritten(
  FlightDirectorDecisionOnAction d,
  Object? decision, {
  DriverName? driver,
}) {
  final parsed = DecisionBody.parse(d.toEntryBody())!;
  final json = jsonDecode(
    utf8.decode(parsed.rest),
  ) as Map<String, Object?>; // cast-ok: a test reads back the object it wrote
  return DecisionBody(parsed.proposal, switch ((parsed.head, driver)) {
    (final AllowHead head, final driver?) => AllowHead(
      driver,
      head.validUntil,
      reads: head.reads.toSet(),
    ),
    (final head, _) => head,
  }, utf8.encode('${jsonEncode({...json, 'decision': decision})}\n')).encode();
}

/// [d]'s decision as its JSON line holds it.
Map<String, Object?> decisionJson(FlightDirectorDecisionOnAction d) {
  final parsed = DecisionBody.parse(d.toEntryBody())!;
  final json = jsonDecode(
    utf8.decode(parsed.rest),
  ) as Map<String, Object?>; // cast-ok: a test reads back the object it wrote
  return json['decision']! as Map<String, Object?>; // cast-ok: as written above
}

void main() {
  group('an allow is read only by the wearing it was decided for', () {
    test('one decided on another trajectory is not for this wearing, '
        'though addressed to this driver', () {
      final body = decide(proposalOf(ReadAction(RelativePath('a.dart'))))
          .toEntryBody();
      final other = idOf('another started root');
      expect(
        FlightDirectorDecisionOnAction.readForDriver(
          body,
          FileDriver(suit),
          wornBy: other,
        ),
        isA<NotForThisWearing>().having(
          (n) => n.decidedFor,
          'decidedFor',
          trajectoryId,
        ),
      );
      expect(
        FlightDirectorDecisionOnAction.readForDriver(
          body,
          FileDriver(suit),
          wornBy: trajectoryId,
        ),
        isA<ForThisDriver>(),
      );
    });
  });

  group("a run's program file", () {
    test(
      'is an absolute, normalised path JSON can carry, and nothing else',
      () {
        for (final good in ['/usr/bin/git', '/opt/suits/r12/programs/ls']) {
          expect(AbsoluteProgramPath.parse(good)?.value, good, reason: good);
        }
        for (final bad in [
          'git',
          'usr/bin/git',
          '',
          '/',
          '/usr/bin/',
          '/usr//bin/git',
          '/usr/./bin/git',
          '/usr/../bin/git',
          '/usr/bin/gi\u0000t',
          '/usr/bin/\uFFFE',
          '/usr/bin/\uD800',
          '/usr/bin/git\n',
          '/usr/bin/g it',
          '/usr/bin/\tgit',
        ]) {
          expect(AbsoluteProgramPath.parse(bad), isNull, reason: bad);
          expect(ProgramsFolder.parse(bad), isNull, reason: bad);
        }
      },
    );

    test("is the ruling's folder and the program's name, and nothing else", () {
      final ls = ProgramName.parse('ls')!;
      final d = decide(
        proposalOf(RunAction(ls, Args.parse(['-l'])!)),
        run: GrantRun(
          by: makeup,
          programsIn: ProgramsFolder.parse('/opt/suits/r12/programs')!,
        ),
      );
      expect(
        (historyOf(d.toEntryBody()).decision
                as AllowedRun) // cast-ok: decided granting
            .file
            .value,
        '/opt/suits/r12/programs/ls',
      );
    });

    test(
      'a recorded run whose file is named for another program is refused',
      () {
        final d = decide(
          proposalOf(
            RunAction(ProgramName.parse('git')!, Args.parse(['log'])!),
          ),
        );
        final run =
            decisionJson(d)['run']!
                as Map<String, Object?>; // cast-ok: as written
        expect(
          whyNot(
            rewritten(d, {
              'run': {...run, 'file': '/bin/sh'},
            }),
          ),
          isNotNull,
        );
        expect(
          whyNot(
            rewritten(d, {
              'run': {...run, 'file': '/usr/bin/xgit'},
            }),
          ),
          isNotNull,
        );
      },
    );

    test('is recorded with the run and reaches the driver as granted', () {
      final d = decide(
        proposalOf(RunAction(ProgramName.parse('git')!, Args.parse(['log'])!)),
      );
      expect(
        (decisionJson(d)['run']!
            as Map<String, Object?>)['file'], // cast-ok: as written
        '/usr/bin/git',
      );
      expect(
        (historyOf(d.toEntryBody()).decision as AllowedRun)
            .file, // cast-ok: decided granting
        gitFile,
      );
      final taken = switch (FlightDirectorDecisionOnAction.readForDriver(
        d.toEntryBody(),
        ProgramDriver(suit),
        wornBy: trajectoryId,
      )) {
        ForThisDriver(:final allow) => allow,
        NotForThisDriver() => fail('not for the program driver'),
        NotForThisWearing() => fail('not for this wearing'),
      };
      expect((taken as AllowedRun).file, gitFile); // cast-ok: decided granting
    });

    test("is in the decision's log line, beside the program's name", () {
      final d = decide(
        proposalOf(RunAction(ProgramName.parse('git')!, Args.parse(['log'])!)),
      );
      expect(d.describe(), contains('run git as /usr/bin/git'));
    });

    test('a recorded run with a missing or relative file is refused', () {
      final d = decide(
        proposalOf(RunAction(ProgramName.parse('git')!, Args.parse(['log'])!)),
      );
      final run =
          decisionJson(d)['run']!
              as Map<String, Object?>; // cast-ok: as written
      expect(
        whyNot(
          rewritten(d, {
            'run': {...run, 'file': 'git'},
          }),
        ),
        isNotNull,
      );
      expect(
        whyNot(
          rewritten(d, {
            'run': {...run}..remove('file'),
          }),
        ),
        isNotNull,
      );
      expect(whyNot(rewritten(d, {'run': run})), isNull);
    });
  });

  test('each case is built from its proposal and addressed to its kind of '
      'driver', () {
    final decided = [for (final p in eachCase()) decide(p).decision];
    expect(
      [for (final d in decided) d.runtimeType],
      [
        AllowedRead,
        AllowedReadBytes,
        AllowedWrite,
        AllowedRun,
        AllowedWebRequests,
        AllowedFetch,
        AllowedModelCall,
        AllowedPost,
        AllowedPost,
      ],
    );
    expect(
      [
        for (final d in decided)
          switch (d) {
            final Allow<Object> allow => allow.addressedTo.driver.name,
            Deny() => 'deny',
          },
      ],
      [
        'file-driver-suit-1',
        'file-driver-suit-1',
        'file-driver-suit-1',
        'program-driver-suit-1',
        'web-driver',
        'web-driver',
        'claude-code-driver',
        'web-driver',
        'web-driver',
      ],
    );
  });

  test("an allow's outcome reads back through its own action's codec", () {
    const stopped = StoppedPartway<Never>(
      why: 'stopped',
      done: null,
      whatWouldFixIt: null,
    );
    for (final proposal in eachCase()) {
      final allow =
          decide(proposal).decision
              as Allow<Object>; // cast-ok: decided granting
      final written = jsonDecode(jsonEncode(allow.outcomeToJson(stopped)));
      expect(
        proposal.action.outcomeFromJson(JsonValue.parse(written)),
        isA<StoppedPartway<Object>>().having((s) => s.why, 'why', 'stopped'),
        reason: allow.runtimeType.toString(),
      );
    }
    final read =
        decide(proposalOf(ReadAction(RelativePath('a.dart')))).decision
            as AllowedRead; // cast-ok: decided granting
    final ran = Ran<ReadResult>(
      ReadText.replacingNonInterchangeCharacters('hi'),
    );
    expect(
      ReadAction(RelativePath('a.dart'))
          .outcomeFromJson(JsonValue.parse(read.outcomeToJson(ran))),
      isA<Ran<ReadResult>>().having(
        (r) => (r.output as ReadText).text, // cast-ok: written as a text
        'text',
        'hi',
      ),
    );
  });

  test('every decision reads back to the same bytes, its head saying allow '
      'or deny', () {
    final decisions = [
      for (final p in eachCase()) decide(p),
      decide(
        proposalOf(ReadAction(RelativePath('a.dart'))),
        read: Refuse(NoRowCovers(rules: rules), reliedOn: [admission]),
      ),
    ];
    for (final d in decisions) {
      final body = d.toEntryBody();
      final back = historyOf(body);
      expect(back.toEntryBody(), body, reason: d.describe());
      expect(back.trajectoryId, trajectoryId);
      expect(back.place, place);
      expect(back.decision.runtimeType, d.decision.runtimeType);
      expect(
        DecisionBody.parse(body)!.head,
        d.decision is Deny ? same(DenyHead.deny) : isA<AllowHead>(),
      );
    }
    final denied = decisions.last.decision;
    expect(denied, isA<Deny>());
    expect(denied.reliedOn, [admission]);
  });

  test('an allow keeps exactly what its proposal asked: the write, the '
      'program and its args, each request', () {
    final write = decide(proposalOf(WriteAction(notes))).decision;
    expect(write, isA<AllowedWrite>());
    final written = (write as AllowedWrite).file; // cast-ok: checked above
    expect((written.path, written.text), (notes.path, notes.text));
    final start =
        decide(proposalOf(RunAction(git, Args.parse(['log', '-1'])!))).decision
            as AllowedRun; // cast-ok: a start proposal decided granting
    expect((start.program, start.by), (git, makeup));
    expect(start.args.args, ['log', '-1']);
    final web =
        decide(
              proposalOf(
                MakeWebRequestsAction(
                  ChangingRequests.of([teamsPost('a'), teamsPost('b')])!,
                ),
              ),
            ).decision
            as AllowedWebRequests; // cast-ok: a web proposal decided granting
    expect(
      [for (final r in web.granted.requests) r.request.proposed.body?.text],
      [teamsMessageOf('a'), teamsMessageOf('b')],
    );
    expect([for (final r in web.granted.requests) r.by], [byRow, byRow]);
  });

  test("a driver's read returns only an allow addressed to its own driver; "
      'a deny or another driver is nothing for it, not a throw', () {
    final write = decide(proposalOf(WriteAction(notes)));
    final forFiles = FlightDirectorDecisionOnAction.readForDriver(
      write.toEntryBody(),
      FileDriver(suit),
      wornBy: trajectoryId,
    );
    expect(
      switch (forFiles) {
        ForThisDriver(:final allow, :final entry) => (
          allow.runtimeType,
          entry.proposed,
        ),
        NotForThisDriver() => null,
        NotForThisWearing() => null,
      },
      (AllowedWrite, write.proposed),
    );
    for (final driver in <Driver>[
      FileDriver(otherSuit),
      ProgramDriver(suit),
      WebDriver.web,
      ModelDriver.named(claudeCodeDriver)!,
    ]) {
      expect(
        FlightDirectorDecisionOnAction.readForDriver(
          write.toEntryBody(),
          driver,
          wornBy: trajectoryId,
        ),
        isA<NotForThisDriver>(),
        reason: '$driver',
      );
    }
    final model = decide(proposalOf(AskTheModelAction(modelCall)));
    expect(
      FlightDirectorDecisionOnAction.readForDriver(
        model.toEntryBody(),
        ModelDriver.named(claudeCodeDriver)!,
        wornBy: trajectoryId,
      ),
      isA<ForThisDriver>(),
    );
    final denied = decide(
      proposalOf(WriteAction(notes)),
      blocked: {
        StoppedPartwayAt(admission, {ChangesFileAt(notes.path)}),
      },
    );
    expect(
      FlightDirectorDecisionOnAction.readForDriver(
        denied.toEntryBody(),
        FileDriver(suit),
        wornBy: trajectoryId,
      ),
      isA<NotForThisDriver>(),
    );
    // Malformed bytes still throw.
    expect(
      () => FlightDirectorDecisionOnAction.readForDriver(
        Uint8List.fromList(utf8.encode('not a body')),
        FileDriver(suit),
        wornBy: trajectoryId,
      ),
      throwsFormatException,
    );
  });

  test('who a decision is for is read from its head alone: one for another '
      'driver is skipped however its JSON reads, one for this driver that '
      'does not read is refused', () {
    final proposal = ObjectId.of(stored(ReadAction(RelativePath('a.dart'))));
    Uint8List garbageUnder(DecisionHead head) =>
        DecisionBody(proposal, head, utf8.encode('not json at all\n')).encode();
    final toWeb = garbageUnder(
      AllowHead(WebDriver.web.name, until, reads: const {}),
    );
    expect(
      FlightDirectorDecisionOnAction.readForDriver(
        toWeb,
        FileDriver(suit),
        wornBy: trajectoryId,
      ),
      isA<NotForThisDriver>(),
    );
    expect(
      FlightDirectorDecisionOnAction.readForDriver(
        garbageUnder(DenyHead.deny),
        FileDriver(suit),
        wornBy: trajectoryId,
      ),
      isA<NotForThisDriver>(),
    );
    expect(
      () => FlightDirectorDecisionOnAction.readForDriver(
        toWeb,
        WebDriver.web,
        wornBy: trajectoryId,
      ),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          startsWith('decided: not a JSON object'),
        ),
      ),
    );
  });

  test('a recorded post carrying a grant to post through a driver is refused '
      'at its endpoint', () {
    final post = decide(proposalOf(PostAction(content), post: toTeams));
    final postCase =
        decisionJson(post)['post']!
            as Map<String, Object?>; // cast-ok: as written
    final throughDriver = jsonDecode(jsonEncode(postToWhatsApp.toJson()));
    expect(
      whyNot(
        rewritten(post, {
          'post': {...postCase, 'granted': throughDriver},
        }),
      ),
      'decided.decision.post.granted.to: not a post endpoint sent as web '
      'requests',
    );
  });

  test("a recorded deny whose action carries a key an action does not have "
      'is refused', () {
    for (final action in <Action<Object>>[
      ReadAction(RelativePath('a.dart')),
      RunAction(git, Args.parse(['status'])!),
    ]) {
      final deny = decide(
        proposalOf(action),
        read: Refuse(NoRowCovers(rules: rules)),
        run: Refuse(NoRowCovers(rules: rules)),
      );
      final json = decisionJson(deny);
      final recorded =
          json['action']! as Map<String, Object?>; // cast-ok: as written
      expect(
        whyNot(
          rewritten(deny, {
            ...json,
            'action': {...recorded, 'marker-SENTINEL': 1},
          }),
        ),
        'decided.decision.action: carries a key not expected here',
        reason: action.actionCase.wire,
      );
    }
  });

  test('a cross-kind mix has no encoding', () {
    final write = decide(proposalOf(WriteAction(notes)));
    final json = decisionJson(write);
    final writeCase =
        json['write']! as Map<String, Object?>; // cast-ok: as written
    final fetch = decide(
      proposalOf(FetchAction(WebFetch(teams, keep: BodyToKeep.text))),
    );
    final fetchCase = decisionJson(fetch)['fetch'];
    for (final (body, said) in [
      // A write under the web driver.
      (
        rewritten(write, json, driver: WebDriver.web.name),
        'decided.decision.write: addressed to a driver not of its kind',
      ),
      // A model call under a suit's file driver.
      (
        rewritten(
          decide(proposalOf(AskTheModelAction(modelCall))),
          decisionJson(decide(proposalOf(AskTheModelAction(modelCall)))),
          driver: fileDriverOf(suit),
        ),
        'decided.decision.model: addressed to a driver not of its kind',
      ),
      // A write carrying a fetch's request.
      (
        rewritten(write, {
          'write': {...writeCase, 'request': fetchCase},
        }),
        'decided.decision.write: carries a key not expected here',
      ),
      // Two cases in one decision.
      (
        rewritten(write, {'write': writeCase, 'fetch': fetchCase}),
        'decided.decision: not one case',
      ),
      // A start's by on a write.
      (
        rewritten(write, {
          'write': {
            ...writeCase,
            'by': {
              'makeup': {'admission': admission.hex},
            },
          },
        }),
        'decided.decision.write.by: not a row or the person',
      ),
    ]) {
      expect(whyNot(body), startsWith(said));
    }
  });

  test('a model call goes to the driver its sign-in maps to, and one no '
      'driver serves is denied as a grant that does not fit', () {
    final noDriver = decide(
      proposalOf(AskTheModelAction(modelCall)),
      modelDriverOf: (_) => null,
    ).decision;
    expect(switch (noDriver) {
      Deny(reason: NoModelDriverForSignIn(:final signIn)) => signIn,
      _ => null,
    }, sonnet.signIn);
    // The model is told no sign-in.
    expect(
      (noDriver as Deny).why,
      isNot(contains('nick-claude-team')),
    ); // cast-ok: checked above
    // A file, program or web driver's name is no model driver's.
    for (final name in [
      fileDriverOf(suit),
      programDriverOf(suit),
      WebDriver.web.name,
    ]) {
      expect(ModelDriver.named(name), isNull, reason: '$name');
    }
  });

  test('a post is drawn from its own content to the endpoint on record, as '
      'the ruling\'s sign-in', () {
    final teamsPost =
        decide(proposalOf(PostAction(content), post: toTeams)).decision
            as AllowedPost; // cast-ok: a post decided granting
    final granted =
        teamsPost.granted
            as GrantToPostUnderWebAddress; // cast-ok: a Teams endpoint
    expect(granted.to, same(teamsEndpoint));
    expect(
      [
        for (final r in granted.requests)
          (r.proposed.signIn, r.proposed.body?.text),
      ],
      [(hart, teamsMessageOf('done'))],
    );
    expect(teamsPost.by, byRow);
  });

  test('a post through a driver is denied as a grant that does not fit, '
      'and a trajectory with no endpoint is refused', () {
    final whatsApp = decide(
      proposalOf(PostAction(content), post: ThroughDriverEndpoint(ownWhatsApp)),
    ).decision;
    expect(switch (whatsApp) {
      Deny(:final reason) => reason,
      Allow<Object>() => null,
    }, isA<GrantDoesNotFit>());
    expect(
      (whatsApp as Deny).why,
      'no driver sends a post to this endpoint',
    ); // cast-ok: checked above
    final none = decide(proposalOf(PostAction(content))).decision;
    expect(
      (none as Deny).reason,
      isA<RefusedByRules>(),
    ); // cast-ok: no endpoint
    expect(none.why, 'no post endpoint');
  });

  test('a post never blocks and is never blocked', () {
    final post = decide(
      proposalOf(PostAction(content), post: toTeams),
      blocked: {
        StoppedPartwayAt(admission, {
          ChangesAtOrigin(teams),
          const ChangesAnything(),
        }),
      },
    ).decision;
    expect(post, isA<AllowedPost>());
    expect(changesOf(post), isEmpty);
  });

  group('blocking', () {
    final first = fixtureEntryId('the first partial');
    final second = fixtureEntryId('the second partial');
    final inFlight = fixtureEntryId('an allow in flight');
    final file = ChangesFileAt(notes.path);

    Decision writeUnder(Blocked blocked) =>
        decide(proposalOf(WriteAction(notes)), blocked: blocked).decision;

    test('two partials on one target: clearing one leaves it blocked', () {
      final both = {
        StoppedPartwayAt(first, {file}),
        StoppedPartwayAt(second, {file}),
      };
      expect(both, hasLength(2));
      expect(switch (writeUnder(both)) {
        Deny(reason: MayHaveRunBefore(:final previous)) => previous,
        _ => null,
      }, first);
      final firstCleared = {...both}..remove(StoppedPartwayAt(first, {}));
      expect(switch (writeUnder(firstCleared)) {
        Deny(reason: MayHaveRunBefore(:final previous)) => previous,
        _ => null,
      }, second);
      expect(writeUnder({}), isA<AllowedWrite>());
    });

    test('an allow in flight gives WaitsOn, and a partial run comes first', () {
      expect(
        switch (writeUnder({
          InFlight(inFlight, {file}),
        })) {
          Deny(reason: WaitsOn(:final allow, :final target)) => (allow, target),
          _ => null,
        },
        (inFlight, file),
      );
      expect(switch (writeUnder({
        InFlight(inFlight, {file}),
        StoppedPartwayAt(first, {file}),
      })) {
        Deny(:final reason) => reason,
        Allow<Object>() => null,
      }, isA<MayHaveRunBefore>());
      // Another file isn't blocked.
      expect(
        writeUnder({
          InFlight(inFlight, {ChangesFileAt(RelativePath('other.txt'))}),
        }),
        isA<AllowedWrite>(),
      );
    });

    test('a start that stopped partway blocks every change', () {
      final startPartial = {
        StoppedPartwayAt(first, {
          ChangesThroughProgram(git),
          const ChangesAnything(),
        }),
      };
      expect(writeUnder(startPartial), isA<Deny>());
      expect(
        decide(
          proposalOf(FetchAction(WebFetch(teams, keep: BodyToKeep.text))),
          blocked: startPartial,
        ).decision,
        isA<Deny>(),
      );
      expect(
        decide(
          proposalOf(RunAction(git, Args.parse(['status'])!)),
          blocked: startPartial,
        ).decision,
        isA<Deny>(),
      );
    });

    test('a start is blocked by any earlier change, partial or in flight', () {
      final start = proposalOf(RunAction(git, Args.parse(['status'])!));
      Object? blockedBy(Blocked blocked) =>
          switch (decide(start, blocked: blocked).decision) {
            Deny(reason: MayHaveRunBefore(:final target)) => target,
            Deny(reason: WaitsOn(:final target)) => target,
            _ => null,
          };
      expect(
        blockedBy({
          StoppedPartwayAt(first, {file}),
        }),
        file,
      );
      expect(
        blockedBy({
          InFlight(inFlight, {ChangesAtOrigin(teams)}),
        }),
        ChangesAtOrigin(teams),
      );
      expect(decide(start, blocked: {}).decision, isA<AllowedRun>());
    });

    test("a deny names the blocking entry's target, not the proposed "
        'change', () {
      // A partial start blocks a write through its ChangesAnything.
      expect(switch (writeUnder({
        StoppedPartwayAt(first, {
          ChangesThroughProgram(git),
          const ChangesAnything(),
        }),
      })) {
        Deny(reason: MayHaveRunBefore(:final target)) => target,
        _ => null,
      }, const ChangesAnything());
    });

    test('ChangesAnything meets every target, both ways', () {
      const anything = ChangesAnything();
      final targets = <WhatAnActionChanges>[
        file,
        ChangesAtOrigin(teams),
        ChangesThroughProgram(git),
        const ChangesAtAnyOrigin(),
        anything,
      ];
      expect([for (final t in targets) anything.blocks(t)], everyElement(true));
      expect([for (final t in targets) t.blocks(anything)], everyElement(true));
    });

    test('any origin blocks every origin, both ways, and no file', () {
      const any = ChangesAtAnyOrigin();
      expect(any.blocks(ChangesAtOrigin(teams)), isTrue);
      expect(ChangesAtOrigin(teams).blocks(any), isTrue);
      expect(any.blocks(file), isFalse);
      expect(
        ChangesAtOrigin(teams).blocks(ChangesAtOrigin(downloads)),
        isFalse,
      );
    });
  });

  test('what an allow changes counts every origin its redirect rules can '
      'reach', () {
    final toDownloads = decide(
      proposalOf(MakeWebRequestsAction(ChangingRequests.of([teamsPost('a')])!)),
      web: GrantWebRequests(
        ruleFor: (_) => (
          rule: RedirectsTo.of([HttpsOrigin.of(downloads)!])!,
          keeps: const KeepsWholeBody(),
          by: byRow,
        ),
      ),
    ).decision;
    expect(changesOf(toDownloads), {
      ChangesAtOrigin(teams),
      ChangesAtOrigin(downloads),
    });
    final anywhere = decide(
      proposalOf(FetchAction(WebFetch(downloads, keep: BodyToKeep.text))),
      fetch: const GrantFetch(
        rule: RedirectsToAnyPublicSite(),
        keeps: KeepsWholeBody(),
        by: AllowedByPerson(),
      ),
    ).decision;
    expect(changesOf(anywhere), {
      ChangesAtOrigin(downloads),
      const ChangesAtAnyOrigin(),
    });
    expect(
      changesOf(decide(proposalOf(ReadAction(RelativePath('a')))).decision),
      isEmpty,
    );
  });

  test('a redirect rule its request can not follow is a grant that does not '
      'fit, never an allow', () {
    // Any public site is never paired with a request that has a sign-in.
    final signed = decide(
      proposalOf(MakeWebRequestsAction(ChangingRequests.of([teamsPost('a')])!)),
      web: GrantWebRequests(
        ruleFor: (_) => (
          rule: const RedirectsToAnyPublicSite(),
          keeps: const KeepsWholeBody(),
          by: byRow,
        ),
      ),
    ).decision;
    expect(
      (signed as Deny).reason,
      isA<GrantDoesNotFit>(),
    ); // cast-ok: checked by type
  });

  final onlyIds = KeepsJsonFields(
    JsonFieldsToKeep.of({JsonFieldName.parse('id')!: const KeptScalar()})!,
  );

  test('a keep rule its fetch can not pair with is denied as a keep rule that '
      'does not fit, never an allow', () {
    final bytes = decide(
      proposalOf(FetchAction(WebFetch(downloads, keep: BodyToKeep.bytes))),
      fetch: GrantFetch(
        rule: const FollowsNoRedirect(),
        keeps: onlyIds,
        by: const AllowedByPerson(),
      ),
    );
    expect(
      (bytes.decision as Deny).reason,
      isA<KeepRuleDoesNotFit>(),
    ); // cast-ok: checked by type
    final back = historyOf(bytes.toEntryBody());
    expect(
      (back.decision as Deny).reason,
      isA<KeepRuleDoesNotFit>(),
    ); // cast-ok: checked by type
  });

  final postKeepingBytes = ProposedRequest.change(
    teams,
    method: ChangingMethod.post,
    path: conversation,
    signIn: hart,
    body: RequestBody(teamsMessageOf('hi'), ContentType.json),
    keep: BodyToKeep.bytes,
  );

  test('a keep rule a web request can not pair with is denied as a keep rule '
      'that does not fit, never an allow', () {
    final decided = decide(
      proposalOf(
        MakeWebRequestsAction(ChangingRequests.of([postKeepingBytes])!),
      ),
      web: GrantWebRequests(
        ruleFor: (_) =>
            (rule: const FollowsNoRedirect(), keeps: onlyIds, by: byRow),
      ),
    );
    expect(
      (decided.decision as Deny).reason,
      isA<KeepRuleDoesNotFit>(),
    ); // cast-ok: checked by type
  });

  test('a recorded allow whose keep rule its request can not pair with is '
      'refused at its keeps', () {
    final fetch = decide(
      proposalOf(FetchAction(WebFetch(downloads, keep: BodyToKeep.bytes))),
    );
    final fetchCase =
        decisionJson(fetch)['fetch']!
            as Map<String, Object?>; // cast-ok: as written
    expect(
      whyNot(
        rewritten(fetch, {
          'fetch': {...fetchCase, 'keeps': encodeResponseBodyRule(onlyIds)},
        }),
      ),
      'decided.decision.fetch.keeps: can not be granted to its fetch',
    );

    final web = decide(
      proposalOf(
        MakeWebRequestsAction(ChangingRequests.of([postKeepingBytes])!),
      ),
    );
    final webCase =
        decisionJson(web)['makeWebRequests']!
            as Map<String, Object?>; // cast-ok: as written
    final asked =
        (webCase['requests']! as List<Object?>).single!
            as Map<String, Object?>; // cast-ok: as written
    expect(
      whyNot(
        rewritten(web, {
          'makeWebRequests': {
            ...webCase,
            'requests': [
              {...asked, 'keeps': encodeResponseBodyRule(onlyIds)},
            ],
          },
        }),
      ),
      'decided.decision.makeWebRequests.requests[0].keeps: can not be granted '
      'to its request',
    );
  });

  test('a recorded allow with a web field it can not read is refused at that '
      'field, by its whole path, never repeating what it held', () {
    final fetch = decide(
      proposalOf(FetchAction(WebFetch(downloads, keep: BodyToKeep.text))),
    );
    final fetchCase =
        decisionJson(fetch)['fetch']!
            as Map<String, Object?>; // cast-ok: as written
    final fetchRequest =
        fetchCase['request']! as Map<String, Object?>; // cast-ok: as written
    final web = decide(
      proposalOf(
        MakeWebRequestsAction(ChangingRequests.of([postKeepingBytes])!),
      ),
    );
    final webCase =
        decisionJson(web)['makeWebRequests']!
            as Map<String, Object?>; // cast-ok: as written
    final asked =
        (webCase['requests']! as List<Object?>).single!
            as Map<String, Object?>; // cast-ok: as written
    final askedRequest =
        asked['request']! as Map<String, Object?>; // cast-ok: as written
    Map<String, Object?> oneAsked(Map<String, Object?> changed) => {
      'makeWebRequests': {
        ...webCase,
        'requests': [
          {...asked, ...changed},
        ],
      },
    };

    final refusals = [
      whyNot(
        rewritten(fetch, {
          'fetch': {
            ...fetchCase,
            'keeps': {'rule': 'marker-SENTINEL'},
          },
        }),
      ),
      whyNot(
        rewritten(fetch, {
          'fetch': {
            ...fetchCase,
            'redirects': {'rule': 'marker-SENTINEL'},
          },
        }),
      ),
      whyNot(
        rewritten(fetch, {
          'fetch': {
            ...fetchCase,
            'request': {...fetchRequest, 'keep': 'marker-SENTINEL'},
          },
        }),
      ),
      whyNot(
        rewritten(
          web,
          oneAsked({
            'keeps': {'rule': 'marker-SENTINEL'},
          }),
        ),
      ),
      whyNot(
        rewritten(
          web,
          oneAsked({
            'redirects': {'rule': 'marker-SENTINEL'},
          }),
        ),
      ),
      whyNot(
        rewritten(
          web,
          oneAsked({
            'request': {...askedRequest, 'method': 'marker-SENTINEL'},
          }),
        ),
      ),
    ];
    expect(refusals, [
      'decided.decision.fetch.keeps.rule: not one of `wholeBody`, '
          '`jsonFields`',
      'decided.decision.fetch.redirects.rule: not one of `none`, '
          '`stayUnder`, `to`, `toAnyPublicSite`',
      'decided.decision.fetch.request.keep: not a body to keep',
      'decided.decision.makeWebRequests.requests[0].keeps.rule: not one of '
          '`wholeBody`, `jsonFields`',
      'decided.decision.makeWebRequests.requests[0].redirects.rule: not one '
          'of `none`, `stayUnder`, `to`, `toAnyPublicSite`',
      'decided.decision.makeWebRequests.requests[0].request.method: not a '
          'method',
    ]);
    expect(refusals, everyElement(isNot(contains('SENTINEL'))));
  });

  test('a recorded post whose drawn requests can not be read is refused by '
      'their whole path, never repeating what they held', () {
    final post = decide(proposalOf(PostAction(content), post: toTeams));
    final postCase =
        decisionJson(post)['post']!
            as Map<String, Object?>; // cast-ok: as written
    final granted =
        postCase['granted']! as Map<String, Object?>; // cast-ok: as written
    final drawn =
        (granted['drawn']! as List<Object?>).single!
            as Map<String, Object?>; // cast-ok: as written
    String? drawnAs(Object? newDrawn) => whyNot(
      rewritten(post, {
        'post': {
          ...postCase,
          'granted': {...granted, 'drawn': newDrawn},
        },
      }),
    );

    final refusals = [
      drawnAs([
        {...drawn, 'method': 'marker-SENTINEL'},
      ]),
      drawnAs('marker-SENTINEL'),
    ];
    expect(refusals, [
      'decided.decision.post.granted.drawn[0].method: not a method',
      'decided.decision.post.granted.drawn: not a list',
    ]);
    expect(refusals, everyElement(isNot(contains('SENTINEL'))));
  });

  group("a post's reading rule", () {
    test('is the writer\'s, recorded with the grant and read back the '
        'same', () {
      for (final (to, rule) in [
        (toTeams, teamsReadingRule),
        (toSlack, slackReadingRule),
      ]) {
        final d = decide(proposalOf(PostAction(content), post: to));
        final body = d.toEntryBody();
        final back = historyOf(body);
        expect(back.toEntryBody(), body);
        final granted = switch (back.decision) {
          AllowedPost(:final granted) => granted,
          _ => fail('not a post'),
        };
        final (readingRule, requests) = (granted.readingRule, granted.requests);
        expect(readingRule, rule);
        expect(
          requests.map((r) => r.keeps),
          everyElement(rule.keeps),
          reason: 'each request keeps only what the rule reads',
        );
      }
    });

    test('a recorded post with no reading rule, or one that does not '
        'read, is refused', () {
      final d = decide(proposalOf(PostAction(content), post: toSlack));
      final postCase =
          decisionJson(d)['post']!
              as Map<String, Object?>; // cast-ok: as written
      final granted =
          postCase['granted']! as Map<String, Object?>; // cast-ok: as written
      String? grantedAs(Map<String, Object?> newGranted) => whyNot(
        rewritten(d, {
          'post': {...postCase, 'granted': newGranted},
        }),
      );
      expect(grantedAs({...granted}..remove('readingRule')), isNotNull);
      expect(
        grantedAs({
          ...granted,
          'readingRule': {
            ...slackReadingRule.toJson(),
            'refusingStatuses': [500],
          },
        }),
        isNotNull,
      );
    });
  });

  test('a run is recorded under `run`', () {
    final d = decide(
      proposalOf(RunAction(ProgramName.parse('git')!, Args.parse(['status'])!)),
    );
    expect(decisionJson(d).keys, ['run']);
    expect(historyOf(d.toEntryBody()).decision, isA<AllowedRun>());
  });

  test('a keep rule is recorded with its allow and reads back as granted', () {
    final fetch = decide(
      proposalOf(FetchAction(WebFetch(downloads, keep: BodyToKeep.text))),
      fetch: GrantFetch(
        rule: const FollowsNoRedirect(),
        keeps: onlyIds,
        by: const AllowedByPerson(),
      ),
    );
    final body = fetch.toEntryBody();
    expect(utf8.decode(body), contains('"keeps"'));
    final back = historyOf(body);
    expect(back.toEntryBody(), body);
    expect(switch (back.decision) {
      AllowedFetch(:final granted) => granted.request.keeps,
      _ => null,
    }, isA<KeepsJsonFields>());
  });

  test("a proposal's id is the hash of what the logbook stored, header and "
      'body', () {
    final bytes = stored(ReadAction(RelativePath('a.dart')));
    final read = ProposalToDecide.read(bytes, (
      id: trajectoryId,
      suit: suit,
      post: null,
    ));
    expect(read.id.hex, ObjectId.of(bytes).hex);
    final elsewhere = utf8.encode(
      '${ActionProposedByAgentLoop.kind}\n${read.id.hex}\n'
      '${ReadAction(RelativePath('a.dart')).proposal(at: place)}',
    );
    expect(
      ProposalToDecide.read(elsewhere, (
        id: trajectoryId,
        suit: suit,
        post: null,
      )).id,
      isNot(read.id),
    );
    for (final (bytes, why) in [
      (utf8.encode('no header'), 'not a logbook request'),
      (utf8.encode('other-kind\n-\n{}'), 'not a proposal'),
      (
        utf8.encode('${ActionProposedByAgentLoop.kind}\n-\n{"action": 1}'),
        'not a proposal',
      ),
    ]) {
      expect(switch (ProposalToDecide.read(bytes, (
        id: trajectoryId,
        suit: suit,
        post: null,
      ))) {
        NotAProposalToDecide(:final why) => why,
        ProposalToDecide() => null,
      }, why);
    }
  });

  test("a deny's reason reads back, the new cases among them", () {
    for (final reason in <DenialReason>[
      MayHaveRunBefore(const ChangesAnything(), previous: admission),
      MayHaveRunBefore(const ChangesAtAnyOrigin(), previous: admission),
      WaitsOn(ChangesFileAt(notes.path), allow: admission),
      NoModelDriverForSignIn(sonnet.signIn),
      const RedirectRuleDoesNotFit(),
      const PostDoesNotFitEndpoint(),
      const NoDriverForPostEndpoint(),
      NoRowCovers(rules: rules),
      HopsSpent(spentAt: admission),
      ...modelRequestRefusals(),
      const RefusedByPerson('stopped'),
    ]) {
      final d = decide(
        proposalOf(ReadAction(RelativePath('a.dart'))),
        read: Refuse(reason),
      );
      final back =
          throughBody(d).decision as Deny; // cast-ok: decided as a deny
      expect(
        (back.reason.runtimeType, back.why, back.by),
        (reason.runtimeType, reason.why, reason.by),
      );
      expect(back.action, isA<ReadAction>());
      if (back.reason case NoModelDriverForSignIn(:final signIn)) {
        expect(signIn, sonnet.signIn);
        expect(back.why, isNot(contains(signIn.name)));
      }
      if (back.reason case HopsSpent(:final spentAt)) {
        expect(spentAt, admission);
      }
      if ((back.reason, reason) case (
        final ModelRequestNotAsNamed read,
        final ModelRequestNotAsNamed written,
      )) {
        expect(read.entry, written.entry);
      }
      if ((back.reason, reason) case (
        ModelRequestTextDoesNotMatchHash(text: final read),
        ModelRequestTextDoesNotMatchHash(text: final written),
      )) {
        expect(read, written);
      }
    }
  });

  group("a model call's reads", () {
    test('its head reads the request, then the system prompt, then the '
        'request pieces', () {
      final body = decide(proposalOf(AskTheModelAction(modelCall)))
          .toEntryBody();
      final head =
          DecisionBody.parse(body)!.head
              as AllowHead; // cast-ok: decided granting
      expect(
        [for (final id in head.reads) id.hex],
        [
          modelCall.request.hex,
          for (final id in modelEntries.systemPromptPieces) id.hex,
          for (final id in modelEntries.requestPieces) id.hex,
        ],
      );
      final back =
          historyOf(body).decision
              as AllowedModelCall; // cast-ok: decided granting
      expect(back.reads, modelRead.reads);
      expect(back.call.request, modelCall.request);
    });

    test('every other allow reads nothing', () {
      for (final proposal in eachCase()) {
        final decision = decide(proposal).decision;
        if (decision case final Allow<Object> allow
            when allow is! AllowedModelCall) {
          expect(allow.reads, isEmpty, reason: allow.runtimeType.toString());
          expect(allow.addressedTo.reads, isEmpty);
        }
      }
    });

    test("a decided call reads only its own call's entries", () {
      final other = modelRequestOf(['You are verbose.'], ['Say bye.']);
      final settings = CallGoesAsStartingModel(sonnet, rules: rules);
      Decision decidedWith(List<Uint8List> entries) => decide(
        proposalOf(AskTheModelAction(modelCall)),
        model: GrantModelCall(
          settings,
          entries: EntriesReadFromTrajectory(trajectoryId, entries),
        ),
      ).decision;

      // Handed another call's entries too, it lists only its own.
      expect(switch (decidedWith([...other.entries, ...modelEntries.entries])) {
        final AllowedModelCall allow => allow.reads,
        _ => null,
      }, modelRead.reads);
      // Handed only another call's entries, its own request is missing.
      expect(switch (decidedWith(other.entries)) {
        Deny(reason: ModelRequestEntryMissing(:final entry)) => entry,
        _ => null,
      }, modelCall.request);
    });

    test("entries read from another trajectory's chain are missing, even "
        'when they are exactly the ones the call names', () {
      final decided = decide(
        proposalOf(AskTheModelAction(modelCall)),
        model: GrantModelCall(
          CallGoesAsStartingModel(sonnet, rules: rules),
          entries: EntriesReadFromTrajectory(
            idOf('another trajectory'),
            modelEntries.entries,
          ),
        ),
      ).decision;
      expect(switch (decided) {
        Deny(reason: ModelRequestEntryMissing(:final entry)) => entry,
        _ => null,
      }, modelCall.request);
    });

    test('a head that reads what its case does not is refused', () {
      final model = decide(proposalOf(AskTheModelAction(modelCall)));
      final write = decide(proposalOf(WriteAction(notes)));
      Uint8List withReads(
        FlightDirectorDecisionOnAction d,
        Set<ObjectId> reads,
      ) {
        final parsed = DecisionBody.parse(d.toEntryBody())!;
        final head = parsed.head as AllowHead; // cast-ok: decided granting
        return DecisionBody(
          parsed.proposal,
          AllowHead(head.driver, head.validUntil, reads: reads),
          parsed.rest,
        ).encode();
      }

      final piece = ObjectId.parse(modelEntries.requestPieces.first.hex)!;
      expect(
        whyNot(withReads(write, {piece})),
        'decided.decision.write: only a model call reads entries',
      );
      expect(
        whyNot(withReads(model, {piece})),
        'decided.decision.model: its head does not read its request first',
      );
      expect(
        whyNot(withReads(model, {})),
        'decided.decision.model: its head does not read its request first',
      );
    });

    test("a refused call's words name no piece's text", () {
      for (final reason in modelRequestRefusals()) {
        final d = decide(
          proposalOf(AskTheModelAction(modelCall)),
          model: Refuse(reason),
        );
        for (final said in [d.describe(), (d.decision as Deny).why]) {
          expect(said, isNot(contains('Say hi')));
          expect(said, isNot(contains('terse')));
        }
      }
    });
  });

  test('a program argument cannot forge a driver line', () {
    final forging = decide(
      proposalOf(
        RunAction(
          git,
          Args.parse([
            'x\ndriver other-driver\nvalid-until 0\n{"forged": true}',
          ])!,
        ),
      ),
    );
    final head =
        DecisionBody.parse(forging.toEntryBody())!.head
            as AllowHead; // cast-ok: decided as an allow
    expect(head.driver, programDriverOf(suit));
    expect(head.validUntil, until);
  });

  test("describing a decision never prints a write's text", () {
    final line = decide(proposalOf(WriteAction(notes))).describe();
    expect(line, contains('notes.txt'));
    expect(line, isNot(contains(notes.text)));
  });

  test('a malformed decision is refused, naming the part', () {
    final read = decide(proposalOf(ReadAction(RelativePath('a.dart'))));
    final readCase =
        decisionJson(read)['read']!
            as Map<String, Object?>; // cast-ok: as written
    for (final (decision, said) in [
      ({'remove': readCase}, 'decided.decision: not a case'),
      ('read', 'decided.decision: not a case'),
      (
        {
          'read': {...readCase, 'path': 42},
        },
        'decided.decision.read.path',
      ),
      (
        {
          'read': {...readCase, 'by': null},
        },
        'decided.decision.read.by: null',
      ),
      (
        {
          'read': {
            ...readCase,
            'by': {
              'startingModel': {'rules': rules.hex},
            },
          },
        },
        'decided.decision.read.by: not a row or the person',
      ),
      (
        {
          'read': {
            ...readCase,
            'reliedOn': ['not hex'],
          },
        },
        'decided.decision.read.reliedOn[0]: not an entry id',
      ),
    ]) {
      expect(whyNot(rewritten(read, decision)), startsWith(said));
    }
  });

  test('a malformed decision is refused without quoting what it read', () {
    const marker = 'marker-SENTINEL';
    final read = decide(proposalOf(ReadAction(RelativePath('a.dart'))));
    final readCase =
        decisionJson(read)['read']!
            as Map<String, Object?>; // cast-ok: as written
    final deny = decide(
      proposalOf(ReadAction(RelativePath('a.dart'))),
      read: Refuse(NoRowCovers(rules: rules)),
    );
    final denyJson = decisionJson(deny);
    final action =
        denyJson['action']! as Map<String, Object?>; // cast-ok: as written
    final model = decide(proposalOf(AskTheModelAction(modelCall)));
    final modelCase =
        decisionJson(model)['model']!
            as Map<String, Object?>; // cast-ok: as written
    final refusals = [
      for (final (d, decision) in [
        // An allow's case tag, as an object, as one holding no object,
        // and as a bare word.
        (read, {marker: readCase}),
        (read, {marker: 1}),
        (read, marker),
        // A key no case has, holding a value and holding null.
        (
          read,
          {
            'read': {...readCase, marker: 1},
          },
        ),
        (
          read,
          {
            'read': {...readCase, marker: null},
          },
        ),
        // A case under an allow's `by`, a deny's `why` and its `target`.
        (
          read,
          {
            'read': {
              ...readCase,
              'by': {marker: <String, Object?>{}},
            },
          },
        ),
        (
          deny,
          {
            ...denyJson,
            'why': {marker: <String, Object?>{}},
          },
        ),
        (
          deny,
          {
            ...denyJson,
            'why': {
              'mayHaveRunBefore': {'target': marker, 'previous': rules.hex},
            },
          },
        ),
        // A model call's granted settings.
        (
          model,
          {
            'model': {
              ...modelCase,
              'granted': {marker: <String, Object?>{}},
            },
          },
        ),
        (
          model,
          {
            'model': {
              ...modelCase,
              'granted': {marker: 1},
            },
          },
        ),
        // An action's case in a deny.
        (
          deny,
          {
            ...denyJson,
            'action': {...action, 'action': marker},
          },
        ),
      ])
        whyNot(rewritten(d, decision)),
    ];
    expect(refusals, [
      'decided.decision: not a case',
      'decided.decision: not a case',
      'decided.decision: not a case',
      'decided.decision.read: carries a key not expected here',
      'decided.decision.read: carries a key not expected here',
      'decided.decision.read.by: not a case',
      'decided.decision.why: not a case',
      'decided.decision.why.mayHaveRunBefore.target: not a case',
      'decided.decision.model.granted: not a case',
      'decided.decision.model.granted: not a case',
      'decided.decision.action: `action.action` is not one of `read`, '
          '`read-bytes`, `write`, `run`, `make-web-requests`, `fetch`, '
          '`post-to-trajectory-conversation`, `model`',
    ]);
    for (final why in refusals) {
      expect(why, isNot(contains('SENTINEL')));
    }
  });

  group('what a driver reads from its allow', () {
    /// [proposal] decided granting, read back as a driver of [driver]
    /// reads it.
    Allow<Object> takenBy(
      ProposalToDecide proposal,
      Driver driver, {
      WebRequestsRuling? web,
      FetchRuling? fetch,
      ModelCallRuling? model,
    }) => switch (FlightDirectorDecisionOnAction.readForDriver(
      decide(proposal, web: web, fetch: fetch, model: model).toEntryBody(),
      driver,
      wornBy: trajectoryId,
    )) {
      ForThisDriver(:final allow) => allow,
      NotForThisDriver() => fail('not for $driver'),
      NotForThisWearing() => fail('not for this wearing'),
    };

    test('web requests reach the driver exactly as the allow holds them, '
        'each bound to its own rule', () {
      final toDownloads = RedirectsTo.of([HttpsOrigin.of(downloads)!])!;
      final allow = takenBy(
        proposalOf(
          MakeWebRequestsAction(
            ChangingRequests.of([teamsPost('a'), teamsPost('b')])!,
          ),
        ),
        WebDriver.web,
        web: GrantWebRequests(
          ruleFor: (request) => (
            rule: request.body?.text == teamsMessageOf('a')
                ? const FollowsNoRedirect()
                : toDownloads,
            keeps: const KeepsWholeBody(),
            by: byRow,
          ),
        ),
      ) as AllowedWebRequests; // cast-ok: decided granting
      final requests = [for (final r in allow.granted.requests) r.request];
      expect(
        [
          for (final r in requests)
            (r.proposed.origin, r.proposed.signIn, r.proposed.body?.text),
        ],
        [
          (teams, hart, teamsMessageOf('a')),
          (teams, hart, teamsMessageOf('b')),
        ],
      );
      expect(
        [for (final r in requests) r.redirects],
        [const FollowsNoRedirect(), toDownloads],
      );
    });

    test('a fetch reaches the driver as one GET bound to its one rule, '
        'keeping its body as asked', () {
      final toTeams = RedirectsTo.of([HttpsOrigin.of(teams)!])!;
      final allow = takenBy(
        proposalOf(
          FetchAction(
            WebFetch(
              downloads,
              path: WebPath.parse('/report.docx')!,
              keep: BodyToKeep.bytes,
            ),
          ),
        ),
        WebDriver.web,
        fetch: GrantFetch(
          rule: toTeams,
          keeps: const KeepsWholeBody(),
          by: const AllowedByPerson(),
        ),
      ) as AllowedFetch; // cast-ok: decided granting
      final fetch = allow.granted.request;
      expect(fetch.proposed.method, Method.get);
      expect(
        (fetch.proposed.origin, fetch.proposed.path, fetch.proposed.keep),
        (downloads, WebPath.parse('/report.docx'), BodyToKeep.bytes),
      );
      expect(fetch.proposed.body, isNull);
      expect(fetch.redirects, toTeams);
    });

    test('a post sends exactly the requests its writer drew, to the '
        "record's endpoint, as the ruling's sign-in", () {
      final teamsPost =
          (takenBy(
                proposalOf(PostAction(content), post: toTeams),
                WebDriver.web,
              ) as AllowedPost) // cast-ok: decided granting
              .granted;
      expect(teamsPost.to, teamsEndpoint);
      expect(teamsPost.asSignIn, hart);
      expect(
        [
          for (final r in teamsPost.requests)
            (
              r.proposed.path,
              r.proposed.signIn,
              r.proposed.body?.text,
              r.redirects,
            ),
        ],
        [
          (
            conversation,
            hart,
            teamsMessageOf('done'),
            RedirectsStayUnder(teamsEndpoint.prefix),
          ),
        ],
      );
      final slackPost =
          (takenBy(
                proposalOf(PostAction(content), post: toSlack),
                WebDriver.web,
              ) as AllowedPost) // cast-ok: decided granting
              .granted;
      expect(slackPost.to, slackEndpoint);
      expect(
        [for (final r in slackPost.requests) jsonDecode(r.proposed.body!.text)],
        [
          {'channel': 'C123', 'text': 'done'},
        ],
      );
      expect(slackPost.requests.single.proposed.signIn, hart);
    });

    test("a model call is handed the allow's own request id and "
        'settings', () {
      final settings = CallGoesAsStartingModel(sonnet, rules: rules);
      final allow = takenBy(
        proposalOf(AskTheModelAction(modelCall)),
        ModelDriver.named(claudeCodeDriver)!,
        model: GrantModelCall(
          settings,
          entries: EntriesReadFromTrajectory(
            trajectoryId,
            modelEntries.entries,
          ),
        ),
      ) as AllowedModelCall; // cast-ok: decided granting
      expect(allow.call.request, modelCall.request);
      expect(
        switch (allow.granted) {
          CallGoesAsStartingModel(:final settings, :final rules) => (
            settings,
            rules,
          ),
          _ => null,
        },
        (sonnet, rules),
      );
    });

    test('a read, a write and a run carry their own path, file, or '
        'program and args', () {
      expect(
        (takenBy(
              proposalOf(ReadAction(RelativePath('a.dart'))),
              FileDriver(suit),
            ) as AllowedRead) // cast-ok: decided granting
            .path,
        RelativePath('a.dart'),
      );
      expect(
        (takenBy(
              proposalOf(ReadBytesAction(RelativePath('a.docx'))),
              FileDriver(suit),
            ) as AllowedReadBytes) // cast-ok: decided granting
            .path,
        RelativePath('a.docx'),
      );
      final file =
          (takenBy(proposalOf(WriteAction(notes)), FileDriver(suit))
                  as AllowedWrite) // cast-ok: decided granting
              .file;
      expect((file.path, file.text), (notes.path, notes.text));
      final run = takenBy(
        proposalOf(RunAction(git, Args.parse(['log', '-1'])!)),
        ProgramDriver(suit),
      ) as AllowedRun; // cast-ok: decided granting
      expect(run.program, git);
      expect(run.args.args, ['log', '-1']);
    });
  });

  group('the entry body', () {
    final allow = decide(proposalOf(ReadAction(RelativePath('a.dart'))));
    final deny = decide(
      proposalOf(ReadAction(RelativePath('a.dart'))),
      read: Refuse(NoRowCovers(rules: rules)),
    );

    test('after the head comes exactly one line of JSON, beginning `{`', () {
      for (final d in [allow, deny]) {
        final rest = utf8.decode(DecisionBody.parse(d.toEntryBody())!.rest);
        expect(rest, startsWith('{'));
        expect(rest, endsWith('\n'));
        expect('\n'.allMatches(rest), hasLength(1));
        expect(
          (jsonDecode(
            rest,
          ) as Map<String, Object?>).keys, // cast-ok: as written
          unorderedEquals(['trajectory', 'place', 'decision']),
        );
      }
    });

    test('the JSON line never names the proposal: the parent line does', () {
      final parsed = DecisionBody.parse(allow.toEntryBody())!;
      expect(parsed.proposal.hex, allow.proposed.hex);
      expect(utf8.decode(parsed.rest), isNot(contains(allow.proposed.hex)));
    });

    test("an allow's head is its driver and valid-until; a deny's has no "
        'lines', () {
      final allowHead = DecisionBody.parse(allow.toEntryBody())!.head;
      expect(
        switch (allowHead) {
          AllowHead(:final driver, :final validUntil) => (driver, validUntil),
          DenyHead() => null,
        },
        (fileDriverOf(suit), until),
      );
      final denyBody = DecisionBody.parse(deny.toEntryBody())!;
      expect(denyBody.head, same(DenyHead.deny));
      expect(utf8.decode(denyBody.rest), isNot(contains('driver ')));
    });

    test('a body is refused unless its head and its line are as written', () {
      Uint8List withRest(FlightDirectorDecisionOnAction d, List<int> rest) {
        final parsed = DecisionBody.parse(d.toEntryBody())!;
        return DecisionBody(
          parsed.proposal,
          parsed.head,
          Uint8List.fromList(rest),
        ).encode();
      }

      final line = DecisionBody.parse(allow.toEntryBody())!.rest;
      final allowJson = decisionJson(allow);
      final denyJson = decisionJson(deny);
      for (final (body, said) in [
        (
          withRest(allow, [...line, ...utf8.encode('{}\n')]),
          'decided: not one',
        ),
        (withRest(allow, line.sublist(0, line.length - 1)), 'decided: not one'),
        (withRest(allow, [0xff, 0xfe, 0x0a]), 'decided: not UTF-8'),
        (withRest(allow, utf8.encode('[1]\n')), 'decided: not a JSON object'),
        // An allow's case under a deny's head, and the other way round.
        (
          rewritten(deny, allowJson),
          'decided.decision: carries a key not expected here',
        ),
        (rewritten(allow, denyJson), 'decided.decision: not one case'),
        (
          Uint8List.fromList([...allow.toEntryBody().take(64)]),
          'decided: not a decision entry body',
        ),
      ]) {
        expect(whyNot(body), startsWith(said));
      }
    });
  });

  test("a post's grant refuses what its endpoint can't send", () {
    for (final (draws, why) in [
      // Outside the endpoint's prefix.
      (
        () => [
          ProposedRequest.change(
            teams,
            method: ChangingMethod.post,
            path: WebPath.parse('/v3/conversations/other/activities')!,
            body: RequestBody(teamsMessageOf('x'), ContentType.json),
          ),
        ],
        'outside the prefix',
      ),
      // A GET.
      (() => [ProposedRequest.get(teams, path: conversation)], 'a GET'),
      // Nothing drawn.
      (() => <ProposedRequest>[], 'nothing'),
      // The writer throws an exception, or a bug's error.
      (() => throw const FormatException('cannot write'), 'an exception'),
      (() => throw RangeError.range(9, 0, 4), 'an error'),
    ]) {
      final post = decide(
        proposalOf(
          PostAction(content),
          post: UnderWebAddressWithWriter(
            teamsEndpoint,
            _DrawsTeamsRequests(draws),
          ),
        ),
      ).decision;
      expect(
        switch (post) {
          Deny(:final reason) => reason,
          Allow<Object>() => null,
        },
        isA<GrantDoesNotFit>(),
        reason: why,
      );
    }
  });

  test('a writer that throws is a recorded deny, not a throw', () {
    for (final endpoint in <PostEndpointWithWriter>[
      UnderWebAddressWithWriter(
        teamsEndpoint,
        _DrawsTeamsRequests(() => throw StateError('writer bug')),
      ),
      PinnedBodyWithWriter(slackEndpoint, _ThrowsPinnedPieces()),
    ]) {
      final d = decide(proposalOf(PostAction(content), post: endpoint));
      expect(switch (throughBody(d).decision) {
        Deny(:final reason) => reason,
        Allow<Object?>() => null,
      }, isA<PostDoesNotFitEndpoint>());
    }
  });

  test('an allow no rule governs writes no by, and reads back as null', () {
    for (final d in [
      decide(proposalOf(ReadAction(RelativePath('a.dart')))),
      decide(
        proposalOf(ReadBytesAction(RelativePath('a.docx'))),
        read: const GrantRead(by: null),
      ),
    ]) {
      final json = decisionJson(d);
      expect(
        (json.values.single as Map<String, Object?>).keys,
        isNot(contains('by')),
      ); // cast-ok: as written
      expect(switch (throughBody(d).decision) {
        AllowedRead(:final by) || AllowedReadBytes(:final by) => by,
        _ => byRow,
      }, isNull);
    }
    final write = decide(proposalOf(WriteAction(notes)));
    expect(switch (throughBody(write).decision) {
      AllowedWrite(:final by) => by,
      _ => null,
    }, byRow);
  });
}

/// Draws whatever [draws] gives, to test what a Teams grant refuses.
final class _DrawsTeamsRequests
    implements WritesPostRequests<PostsUnderWebAddress> {
  _DrawsTeamsRequests(this.draws);

  final List<ProposedRequest> Function() draws;

  @override
  List<ProposedRequest> draw(
    PostsUnderWebAddress to,
    TrajectoryId trajectory,
    PostContent content,
  ) => draws();

  @override
  CreationReadingRule get readingRule => teamsReadingRule;
}

/// A Slack writer with a bug: cutting the text throws.
final class _ThrowsPinnedPieces implements WritesPinnedBodyPostRequests {
  @override
  Set<({Origin origin, WebPath path})> get addresses => {
    (origin: slackEndpoint.origin, path: slackEndpoint.path),
  };

  @override
  List<PostText> draw(
    PostsWithPinnedBodyFields to,
    TrajectoryId trajectory,
    PostContent content,
  ) => throw RangeError.range(9, 0, 4);

  @override
  CreationReadingRule get readingRule => slackReadingRule;
}
