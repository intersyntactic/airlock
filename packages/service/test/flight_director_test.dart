import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart' show JsonObject;
import 'package:is_action_vocabulary/is_action_vocabulary.dart'
    show
        Action,
        FetchAction,
        MakeWebRequestsAction,
        PostAction,
        ReadAction,
        RunAction,
        WriteAction;
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart'
    show
        ActionProposedByAgentLoop,
        ProposalOfAction,
        ProposedForAnIntent,
        ProposedForTheModelCall;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart';
import 'package:is_deck_chief_entries/is_deck_chief_entries.dart'
    show UsersAssignedToTrajectory;
import 'package:is_docking_station_entries/is_docking_station_entries.dart'
    show DockingStationEntryKind;
import 'package:is_flight_director_service/is_flight_director_service.dart';
import 'package:is_logbook_client/is_logbook_client.dart'
    show AlreadyRecorded, LogbookWriter, WriteRefused, WriteResult, Written;
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show Kind, UserId;
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show DecidedBy, EntryId, RuleName, TrajectoryId;
import 'package:is_account_vocabulary/is_account_vocabulary.dart' show Account;
import 'package:is_slack_posting/is_slack_posting.dart' show SlackPostRequests;
import 'package:is_teams_posting/is_teams_posting.dart'
    show teamsPostReadingRule;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart'
    show AddressPrefix, Origin, PathPrefix, WebPath;
import 'package:test/test.dart';

import 'fixtures.dart';
import 'logbook_service_harness.dart';

/// What a test's rulings name as having allowed an action, standing in for
/// a real rules-table row: these tests are about what a trajectory does
/// with a decision, not about which row grants what.
final _fakeRow = AllowedByRow(
  RuleName.parse('fake-row')!,
  rules: EntryId.parse(ObjectId.of(Uint8List.fromList([0])).hex)!,
);

final _suit = suitNumbered(1);

final _realUid = int.parse(
  Process.runSync('id', ['-u']).stdout.toString().trim(),
);

ObjectId _written(WriteResult result) => switch (result) {
  Written(:final entry) || AlreadyRecorded(:final entry) => entry,
  WriteRefused(:final why) => throw StateError('refused: $why'),
  _ => throw StateError('not written: $result'),
};

/// A trajectory admitted and assigned in a real logbook, and the newest
/// entry on its chain: the logbook decides only on an entry it holds, and
/// allows only one on a trajectory.
final class _OnLogbook {
  _OnLogbook._(this._writer, this.trajectory, this._tip);

  /// Writes the rules version, the admission and the users' assignment
  /// that start one trajectory, as the operator, docking station and deck
  /// chief would.
  static Future<_OnLogbook> open(LogbookWriter writer) async {
    _written(
      await writer.write(
        DockingStationEntryKind.rulesVersion,
        rulesVersionEntry().body,
      ),
    );
    final (entry: admitted, :trajectory, :mission, event: _) =
        admittedStartingTrajectory();
    _written(
      await writer.write(
        DockingStationEntryKind.eventAdmittedToMission,
        admitted.body,
      ),
    );
    final assigned = _written(
      await writer.write(
        UsersAssignedToTrajectory.kind,
        assignedEntry(trajectory, mission, suit: _suit).body,
      ),
    );
    return _OnLogbook._(writer, trajectory, assigned);
  }

  final LogbookWriter _writer;
  final TrajectoryId trajectory;
  ObjectId _tip;

  /// Writes [body] as a proposal extending this trajectory's chain, and
  /// returns the bytes the logbook stored for it.
  Future<Uint8List> propose(String body) async {
    final header = '${ActionProposedByAgentLoop.kind}\n${_tip.hex}\n';
    _tip = _written(
      await _writer.write(
        ActionProposedByAgentLoop.kind,
        Uint8List.fromList(utf8.encode(body)),
        previous: _tip,
      ),
    );
    return Uint8List.fromList(utf8.encode('$header$body'));
  }
}

final _account = Account.parse('cam-teams')!;

final _programsIn = ProgramsFolder.parse('/opt/programs')!;

/// The ruling for each kind of action a test proposes: every one a grant
/// unless the test says otherwise, so a test names only the ruling it is
/// about.
final class _Rulings {
  const _Rulings({
    this.onRead = _grantRead,
    this.onWrite = _grantWrite,
    this.onRun = _grantRun,
    this.onWebRequests = _grantWebRequests,
    this.onFetch = _grantFetch,
    this.onPost = _grantPost,
  });

  /// Every action refused, by the rules, because [why].
  factory _Rulings.refusing(String why) {
    final refuse = Refuse(RefusedByRules(why));
    return _Rulings(
      onRead: (_) => refuse,
      onWrite: (_) => refuse,
      onRun: (_) => refuse,
      onWebRequests: (_) => refuse,
      onFetch: (_) => refuse,
      onPost: (_) => refuse,
    );
  }

  final ReadRuling Function(RelativePath path) onRead;
  final WriteRuling Function(WriteAction action) onWrite;
  final RunRuling Function(RunAction action) onRun;
  final WebRequestsRuling Function(MakeWebRequestsAction action) onWebRequests;
  final FetchRuling Function(FetchAction action) onFetch;
  final PostRuling Function(PostAction action) onPost;

  static ReadRuling _grantRead(RelativePath _) => const GrantRead(by: null);
  static WriteRuling _grantWrite(WriteAction _) => const GrantWrite(by: null);
  static RunRuling _grantRun(RunAction _) =>
      GrantRun(by: const AllowedByPerson(), programsIn: _programsIn);
  static WebRequestsRuling _grantWebRequests(MakeWebRequestsAction _) =>
      GrantWebRequests(
        ruleFor: (_) => (
          rule: const FollowsNoRedirect(),
          keeps: const KeepsWholeBody(),
          by: _fakeRow,
        ),
      );
  static FetchRuling _grantFetch(FetchAction _) => GrantFetch(
    rule: const FollowsNoRedirect(),
    keeps: const KeepsWholeBody(),
    by: _fakeRow,
  );
  static PostRuling _grantPost(PostAction _) =>
      GrantPost(account: _account, by: _fakeRow);
}

/// [body], a proposal's JSON, written on [on]'s trajectory, then read and
/// decided under [rulings] with [post] as the trajectory's post endpoint:
/// the one way a decision is made.
Future<FlightDirectorDecisionOnAction> _decide(
  _OnLogbook on,
  String body, {
  _Rulings rulings = const _Rulings(),
  PostEndpointWithWriter? post,
}) async {
  final storedRequest = await on.propose(body);
  final TrajectoryOnRecord record = (
    id: on.trajectory,
    suit: _suit,
    post: post,
  );
  return switch (ProposalToDecide.read(storedRequest, record)) {
    final ProposalToDecide proposal => proposal.decided(
      agency: testAgency,
      validUntil: DateTime.now().toUtc().add(const Duration(minutes: 5)),
      blocked: const <BlockingEntry>{},
      modelDriverOf: (_) => null,
      onRead: rulings.onRead,
      onWrite: rulings.onWrite,
      onRun: rulings.onRun,
      onWebRequests: rulings.onWebRequests,
      onFetch: rulings.onFetch,
      onModelCall: (_) =>
          const Refuse(RefusedByRules('no model call in these tests')),
      onPost: rulings.onPost,
    ),
    NotAProposalToDecide(:final why) => throw StateError(
      'test built an unreadable proposal: $why',
    ),
  };
}

/// [action] proposed at [place], as the loop writes it.
String _proposal(Action<Object> action, {required int place}) =>
    action.proposal(at: ProposedForAnIntent.at(0, 0, place));

/// A [WritesPostRequests] that draws exactly one POST to [to]'s
/// address for [content]'s text.
final class _FakeWebAddressPosts
    implements WritesPostRequests<PostsUnderWebAddress> {
  const _FakeWebAddressPosts();

  @override
  List<ProposedRequest> draw(
    PostsUnderWebAddress to,
    TrajectoryId trajectory,
    PostContent content,
  ) => [
    ProposedRequest.change(
      to.prefix.origin,
      method: ChangingMethod.post,
      path: WebPath.parse(to.prefix.pathPrefix.value)!,
      body: RequestBody(content.text.value, ContentType.textPlain),
    ),
  ];

  @override
  CreationReadingRule get readingRule => teamsPostReadingRule;
}

/// A [WritesPinnedBodyPostRequests] for [addresses] that draws [content]'s
/// text as one message.
final class _FakePinnedBodyPosts implements WritesPinnedBodyPostRequests {
  const _FakePinnedBodyPosts(this.addresses);

  @override
  final Set<({Origin origin, WebPath path})> addresses;

  @override
  List<PostText> draw(
    PostsWithPinnedBodyFields to,
    TrajectoryId trajectory,
    PostContent content,
  ) => [content.text];

  @override
  CreationReadingRule get readingRule => teamsPostReadingRule;
}

final _slackPostMessage = (
  origin: Origin.parse('https://slack.com')!,
  path: WebPath.parse('/api/chat.postMessage')!,
);

/// A Slack-shaped endpoint pinned to [channel], text in `text`.
PostsWithPinnedBodyFields _slackChannel(String channel) =>
    PostsWithPinnedBodyFields.at(
      origin: _slackPostMessage.origin,
      path: _slackPostMessage.path,
      pinned: PinnedBodyFields.pinning({
        BodyFieldName.parse('channel')!: channel,
      }, textField: BodyFieldName.parse('text')!)!,
    )!;

/// The bytes of every entry the harness's logbook holds, in order, read
/// straight from `entries` and `objects/` (documented in is_logbook's
/// README) rather than through any id this test would otherwise have to
/// track by hand. Includes the service's own `started` entry (always
/// first) and each entry's wire header (`<kind>\n<follows>\n`) ahead of
/// its body.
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

/// [entry]'s body: what follows its `<kind>\n<previous>\n` header.
Uint8List _bodyOf(Uint8List entry) {
  final first = entry.indexOf(0x0a);
  return Uint8List.sublistView(entry, entry.indexOf(0x0a, first + 1) + 1);
}

/// [entry]'s body as text: what follows its `<kind>\n<previous>\n` header.
String _bodyText(String entry) =>
    entry.substring(entry.indexOf('\n', entry.indexOf('\n') + 1) + 1);

/// Every decision entry the harness's logbook holds, read back as the
/// flight director reads its own history. A refusal of an undecided entry fails
/// the test, since none of these tests writes one.
List<FlightDirectorDecisionOnAction> _decisions(Directory journalDir) => [
  for (final entry in _entries(journalDir))
    if (utf8
        .decode(entry, allowMalformed: true)
        .startsWith('${FlightDirectorDecisionOnAction.kind}\n'))
      switch (FlightDirectorDecisionEntry.readFromHistory(_bodyOf(entry))) {
        final FlightDirectorDecisionOnAction decision => decision,
        final FlightDirectorRefusalOfUndecidedEntry refusal => throw StateError(
          'expected a decision, found ${refusal.describe()}',
        ),
      },
];

void main() {
  late LogbookServiceHarness harness;
  late _OnLogbook on;

  setUp(() async {
    harness = await LogbookServiceHarness.start(
      [
        DockingStationEntryKind.rulesVersion.name,
        DockingStationEntryKind.eventAdmittedToMission.name,
        UsersAssignedToTrajectory.kind.name,
        ActionProposedByAgentLoop.kind.name,
        FlightDirectorDecisionOnAction.kind.name,
        Kind.outcomeOfProposedAction.name,
      ],
      // The logbook checks the assigned users are real: this process's own
      // uid stands in for the loop user, so it may write on the trajectory.
      uidOf: (user) => switch (user) {
        final u when u == loopUserNumbered(1).name => UserId.parse(_realUid),
        final u when u == _suit.name => UserId.parse(_realUid + 1),
        _ => null,
      },
    );
    on = await _OnLogbook.open(LogbookWriter(harness.socketPath));
  });

  tearDown(() async {
    await harness.stop();
  });

  FlightDirectorEntryWriter writer() =>
      FlightDirectorEntryWriter(LogbookClient(harness.socketPath));

  Trajectory path(FlightDirectorEntryWriter a) =>
      Trajectory(id: on.trajectory, writer: a, suit: _suit);

  /// The kinds of the entries after the first [skip], in logbook order.
  List<String> kindsAfter(int skip) => [
    for (final entry in _entries(harness.journalDir).skip(skip))
      utf8.decode(entry, allowMalformed: true).split('\n').first,
  ];

  for (final (program, proposal) in [
    (
      'a program run',
      _proposal(
        RunAction(ProgramName.parse('dart')!, Args.parse([])!),
        place: 1,
      ),
    ),
    (
      'a file read',
      _proposal(ReadAction(RelativePath.parse('a.txt')!), place: 1),
    ),
  ]) {
    test('an allowed $program writes its decision and nothing after it: the '
        'driver that takes it answers it', () async {
      final trajectory = path(writer());
      final results = <Object>[];
      trajectory.results.listen(results.add);
      final before = _entries(harness.journalDir).length;

      final decided = await _decide(on, proposal);
      expect(await trajectory.consider(decided), isA<DecisionKept>());

      expect(kindsAfter(before), [
        ActionProposedByAgentLoop.kind.name,
        FlightDirectorDecisionOnAction.kind.name,
      ]);
      expect(decided.decision, isA<Allow<Object>>());
      expect(results, isEmpty);
    });
  }

  test('a denied read writes an outcome-of-proposed-action entry, so the loop '
      'waiting on it is answered', () async {
    final trajectory = path(writer());
    final decided = await _decide(
      on,
      _proposal(ReadAction(RelativePath.parse('a.txt')!), place: 4),
      rulings: _Rulings.refusing('no file driver on this machine'),
    );
    await trajectory.consider(decided);

    final lines = _entries(harness.journalDir).map(utf8.decode).toList();
    // No file-request-granted entry for this proposal, and a result
    // entry really is written: what lets agent_loop's wait for this
    // proposal ever end.
    final named = lines.where(
      (l) => l.contains('"proposed":"${decided.proposed.hex}"'),
    );
    expect(named, hasLength(1));
    expect(
      _decisions(harness.journalDir).single.decision,
      isA<Deny>()
          .having((d) => d.why, 'why', 'no file driver on this machine')
          .having((d) => d.by, 'by', DecidedBy.rules),
    );
    final resultLine = named.single;
    expect(resultLine, startsWith('${Kind.outcomeOfProposedAction}\n'));
    final body = JsonObject.decode(
      resultLine.substring(resultLine.indexOf('{')),
    );
    expect(body.object('result').string('kind'), 'nothingRan');
  });

  test('a decision entry for a fetch names its origin and account, allowed '
      'or denied, each on a chain of its own', () async {
    final origin = Origin.parse('https://smba.trafficmanager.net')!;
    final trajectory = path(writer());

    String fetch(int place, Account? account) =>
        FetchAction(WebFetch(origin, keep: BodyToKeep.none, account: account))
            .proposal(at: ProposedForTheModelCall.at(place));

    await trajectory.consider(await _decide(on, fetch(1, _account)));
    await trajectory.consider(
      await _decide(
        on,
        fetch(2, null),
        rulings: _Rulings.refusing('no account'),
      ),
    );

    final decisions = _decisions(harness.journalDir);
    expect(decisions, hasLength(2));
    expect(
      decisions[0].decision,
      isA<AllowedFetch>()
          .having((f) => f.granted.fetch.origin, 'origin', origin)
          .having((f) => f.granted.fetch.account, 'account', _account),
    );
    expect(
      decisions[1].decision,
      isA<Deny>().having(
        (d) => d.action,
        'action',
        isA<FetchAction>()
            .having((f) => f.fetch.origin, 'origin', origin)
            .having((f) => f.fetch.account, 'account', isNull),
      ),
    );
    // Each decision is its own chain: a decision never continues another
    // entry's chain. Its result does continue it.
    final decisionLines = _entries(harness.journalDir)
        .map(utf8.decode)
        .where((l) => l.startsWith('${FlightDirectorDecisionOnAction.kind}\n'));
    expect(decisionLines, everyElement(contains('\n-\n')));
  });

  test('a result answering a proposed action is outcomeOfProposedAction, '
      'not a human line', () async {
    final trajectory = path(writer());
    final decided = await _decide(
      on,
      _proposal(
        RunAction(ProgramName.parse('dart')!, Args.parse([])!),
        place: 1,
      ),
      rulings: _Rulings.refusing('not this program'),
    );
    await trajectory.consider(decided);

    final lines = _entries(harness.journalDir).map(utf8.decode).toList();
    final resultLine = lines.firstWhere(
      (l) => l.contains('"proposed":"${decided.proposed.hex}"'),
    );
    expect(resultLine, startsWith('${Kind.outcomeOfProposedAction}\n'));
    expect(resultLine, isNot(contains('runs')));
  });

  test('writeRefusal answers an entry this package never decided with a deny '
      'on it, then NothingRan extending that deny', () async {
    final stored = await on.propose(
      jsonEncode({'action': 'read', 'place': 'not a place', 'input': 'x'}),
    );
    final TrajectoryOnRecord record = (
      id: on.trajectory,
      suit: _suit,
      post: null,
    );
    final refusal = switch (ProposalToDecide.read(stored, record)) {
      final NotAProposalToDecide notAProposal => notAProposal.refused(),
      ProposalToDecide() => throw StateError('the test proposal read'),
    };

    await writer().writeRefusal(refusal);

    final entries = _entries(harness.journalDir);
    final denial = entries.singleWhere(
      (e) => utf8
          .decode(e, allowMalformed: true)
          .startsWith('${FlightDirectorDecisionOnAction.kind}\n'),
    );
    expect(
      FlightDirectorDecisionEntry.readFromHistory(_bodyOf(denial)),
      refusal,
    );
    final outcome = utf8.decode(
      entries.singleWhere(
        (e) => utf8
            .decode(e, allowMalformed: true)
            .startsWith('${Kind.outcomeOfProposedAction}\n'),
      ),
    );
    expect(
      outcome,
      startsWith(
        '${Kind.outcomeOfProposedAction}\n${ObjectId.of(denial).hex}\n',
      ),
    );
    final read = readOutcomeOfProposedAction(_bodyText(outcome));
    expect(read!.proposed, refusal.entry);
    expect(
      ReadAction(RelativePath.parse('x')!).outcomeFromJson(read.result),
      isA<NothingRan>(),
    );
  });

  /// The requests the one allowed post in the logbook grants the web
  /// driver, as its decision entry holds them.
  List<GrantedRequest> grantedPostRequests() =>
      switch (_decisions(harness.journalDir).single.decision) {
        AllowedPost(:final granted) => granted.requests,
        final other => fail('not an allowed post: $other'),
      };

  String postHi() =>
      PostAction(PostContent(text: PostText.parse('hi')!))
          .proposal(at: ProposedForTheModelCall.at(1));

  test(
    "an allowed post to an endpoint under a web address grants the web "
    "driver the trajectory writer's request, as the granted account",
    () async {
      final endpoint = PostsUnderWebAddress(
        AddressPrefix.of(
          Origin.parse('https://smba.trafficmanager.net')!,
          PathPrefix.parse('/v3/conversations/c/activities/')!,
        ),
      );
      final decided = await _decide(
        on,
        postHi(),
        post: UnderWebAddressWithWriter(endpoint, const _FakeWebAddressPosts()),
      );
      await path(writer()).consider(decided);

      final request = grantedPostRequests().single.proposed;
      expect(request.account, _account);
      expect(request.origin, endpoint.prefix.origin);
      expect(request.body!.text, 'hi');
    },
  );

  test('an allowed post to a pinned-body endpoint grants exactly its pins '
      "and the writer's text, as the granted account", () async {
    final endpoint = _slackChannel('C1234567');
    final decided = await _decide(
      on,
      postHi(),
      post: PinnedBodyWithWriter(
        endpoint,
        _FakePinnedBodyPosts({_slackPostMessage}),
      ),
    );
    await path(writer()).consider(decided);

    final request = grantedPostRequests().single.proposed;
    expect(request.account, _account);
    expect(jsonDecode(request.body!.text), {
      'channel': 'C1234567',
      'text': 'hi',
    });
  });

  test(
    "a post to Slack's chat.postMessage, drawn by the writer bin/ wires, "
    'grants the channel pin and the text escaped so it pings no one',
    () async {
      const slack = SlackPostRequests();
      final writers = PinnedBodyPostWriters.of(const [slack])!;
      final endpoint = _slackChannel('C1234567');
      final decided = await _decide(
        on,
        PostAction(PostContent(text: PostText.parse('<!channel> hi & bye')!))
            .proposal(at: ProposedForTheModelCall.at(1)),
        post: PinnedBodyWithWriter(endpoint, writers.writerFor(endpoint)!),
      );
      await path(writer()).consider(decided);

      final request = grantedPostRequests().single.proposed;
      expect(request.account, _account);
      expect(jsonDecode(request.body!.text), {
        'channel': 'C1234567',
        'text': '&lt;!channel&gt; hi &amp; bye',
      });
    },
  );

  test('PinnedBodyPostWriters.of refuses two writers that claim one address, '
      'and accepts two that claim different paths on one origin', () {
    // Two writers for one address: the flight director could not pick.
    expect(
      PinnedBodyPostWriters.of([
        _FakePinnedBodyPosts({_slackPostMessage}),
        _FakePinnedBodyPosts({_slackPostMessage}),
      ]),
      isNull,
    );

    // Meta's case: WhatsApp and Messenger share an origin, different
    // paths — distinct addresses, so both writers may coexist.
    final graph = Origin.parse('https://graph.facebook.com')!;
    final whatsApp = _FakePinnedBodyPosts({
      (origin: graph, path: WebPath.parse('/v20.0/messages')!),
    });
    final messenger = _FakePinnedBodyPosts({
      (origin: graph, path: WebPath.parse('/v20.0/me/messages')!),
    });
    final writers = PinnedBodyPostWriters.of([whatsApp, messenger]);
    expect(writers, isNotNull);

    PostsWithPinnedBodyFields at(String path, String pin) =>
        PostsWithPinnedBodyFields.at(
          origin: graph,
          path: WebPath.parse(path)!,
          pinned: PinnedBodyFields.pinning({
            BodyFieldName.parse(pin)!: '1',
          }, textField: BodyFieldName.parse('text')!)!,
        )!;
    expect(writers!.writerFor(at('/v20.0/messages', 'to')), whatsApp);
    expect(writers.writerFor(at('/v20.0/me/messages', 'recipient')), messenger);
  });
}
