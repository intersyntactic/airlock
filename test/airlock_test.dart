import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checked_json/checked_json.dart' show JsonObject;
import 'package:is_airlock/is_airlock.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart';
import 'package:is_logbook/is_logbook.dart' show Intact;
import 'package:is_logbook_client/is_logbook_client.dart'
    show AlreadyRecorded, LogbookWriter, WriteRefused, WriteResult, Written;
import 'package:is_logbook_format/is_logbook_format.dart' show Kind;
import 'package:is_shapes/is_shapes.dart'
    show DecidedBy, RuleName, TrajectoryId;
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart' show SignIn;
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart'
    show UserId;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart'
    show AddressPrefix, Origin, PathPrefix, WebPath;
import 'package:test/test.dart';

import 'fake_ids.dart';
import 'logbook_service_harness.dart';

/// What a test's rulings name as having allowed a reach, standing in for a
/// real rules-table row: these tests are about what a trajectory does with
/// a decision, not about which row grants what.
final _fakeRow = AllowedByRow(
  RuleName.parse('fake-row')!,
  rules: fakeEntryId(Uint8List.fromList([0])),
);

final _suit = Suit.parse('suit-1')!;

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
  /// that start one trajectory, as the operator, docking station and
  /// trajectory_runner would.
  static Future<_OnLogbook> open(LogbookWriter writer) async {
    Uint8List json(Object? value) =>
        Uint8List.fromList(utf8.encode(jsonEncode(value)));
    await writer.write(
      Kind.parse('rules-version')!,
      json({
        'format': 'v1',
        'startingModel': {
          'signIn': 'nick-claude-team',
          'model': 'claude-opus-5-5',
        },
        'people': <String, Object?>{},
        'rules': <Object?>[],
      }),
    );
    const admittedKind = 'event-admitted-to-mission';
    final admittedBody = json({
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
    final admittedObject = Uint8List.fromList([
      ...utf8.encode('$admittedKind\n-\n'),
      ...admittedBody,
    ]);
    await writer.write(Kind.parse(admittedKind)!, admittedBody);
    final trajectory = fakeTrajectoryId(admittedObject);
    final assigned = _written(
      await writer.write(
        Kind.parse('users-assigned-to-trajectory')!,
        json({
          'trajectory': trajectory.hex,
          'mission': fakeMissionId(admittedObject).hex,
          'loopUser': 'loop-1',
          'suit': 'suit-1',
        }),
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
        Kind.parse(ActionProposedByAgentLoop.kind)!,
        Uint8List.fromList(utf8.encode(body)),
        previous: _tip,
      ),
    );
    return Uint8List.fromList(utf8.encode('$header$body'));
  }
}

final _signIn = SignIn.parse('cam-teams')!;

/// The ruling for each kind of reach a test proposes: every one a grant
/// unless the test says otherwise, so a test names only the ruling it is
/// about.
final class _Rulings {
  const _Rulings({
    this.onRead = _grantRead,
    this.onWrite = _grantWrite,
    this.onStart = _grantStart,
    this.onWebRequests = _grantWebRequests,
    this.onFetch = _grantFetch,
    this.onReply = _grantReply,
  });

  /// Every reach refused, by the rules, because [why].
  factory _Rulings.refusing(String why) {
    final refuse = Refuse(RefusedByRules(why));
    return _Rulings(
      onRead: (_) => refuse,
      onWrite: (_) => refuse,
      onStart: (_) => refuse,
      onWebRequests: (_) => refuse,
      onFetch: (_) => refuse,
      onReply: (_) => refuse,
    );
  }

  final ReadRuling Function(Reads reach) onRead;
  final WriteRuling Function(Writes reach) onWrite;
  final StartRuling Function(Starts reach) onStart;
  final WebRequestsRuling Function(MakesWebRequests reach) onWebRequests;
  final FetchRuling Function(FetchesFromWeb reach) onFetch;
  final ReplyRuling Function(RepliesToOwnConversation reach) onReply;

  static ReadRuling _grantRead(Reads _) => const GrantRead(by: null);
  static WriteRuling _grantWrite(Writes _) => const GrantWrite(by: null);
  static StartRuling _grantStart(Starts _) =>
      const GrantStart(by: AllowedByPerson());
  static WebRequestsRuling _grantWebRequests(MakesWebRequests _) =>
      GrantWebRequests(
        ruleFor: (_) => (
          rule: const FollowsNoRedirect(),
          keeps: const KeepsWholeBody(),
          by: _fakeRow,
        ),
      );
  static FetchRuling _grantFetch(FetchesFromWeb _) => GrantFetch(
    rule: const FollowsNoRedirect(),
    keeps: const KeepsWholeBody(),
    by: _fakeRow,
  );
  static ReplyRuling _grantReply(RepliesToOwnConversation _) =>
      GrantReply(signIn: _signIn, by: _fakeRow);
}

/// [body], a proposal's JSON, written on [on]'s trajectory, then read and
/// decided under [rulings] with [reply] as the trajectory's reply
/// endpoint: the one way a decision is made.
Future<AirlockDecisionOnAction> _decide(
  _OnLogbook on,
  String body, {
  _Rulings rulings = const _Rulings(),
  ReplyEndpointWithWriter? reply,
}) async {
  final storedRequest = await on.propose(body);
  final record = (id: on.trajectory, suit: _suit, reply: reply);
  return switch (ProposalToDecide.read(storedRequest, record)) {
    final ProposalToDecide proposal => proposal.decided(
      validUntil: DateTime.now().toUtc().add(const Duration(minutes: 5)),
      blocked: const <BlockingEntry>{},
      modelDriverOf: (_) => null,
      onRead: rulings.onRead,
      onWrite: rulings.onWrite,
      onStart: rulings.onStart,
      onWebRequests: rulings.onWebRequests,
      onFetch: rulings.onFetch,
      onModelCall: (_) =>
          const Refuse(RefusedByRules('no model call in these tests')),
      onReply: rulings.onReply,
    ),
    NotAProposalToDecide(:final why) => throw StateError(
      'test built an unreadable proposal: $why',
    ),
  };
}

SuccessfulResponse _successful(int code, {String? created}) =>
    switch (ResponseStatus.parse(code)) {
      final SuccessfulStatus status => SuccessfulResponse(
        status,
        created: created == null ? null : CreatedId.parse(created),
      ),
      _ => throw ArgumentError.value(code, 'code', 'not a 2xx'),
    };

UnsuccessfulResponse _unsuccessful(int code, {String? refusedBecause}) =>
    switch (ResponseStatus.parse(code)) {
      final UnsuccessfulStatus status => UnsuccessfulResponse(
        status,
        refusedBecause: refusedBecause,
      ),
      _ => throw ArgumentError.value(code, 'code', 'not unsuccessful'),
    };

Outcome<ServerAssignedMessageId> _postedId(WebResponse response) =>
    switch (response) {
      SuccessfulResponse(created: final id?) => Ran(
        ServerAssignedMessageId.parse(id.value)!,
      ),
      _ => const NothingRan('no id in the response'),
    };

/// A [CarriesOutWebRequests] that hands every [GrantedRequest] to [onSend]
/// and sends back whatever it returns.
final class _FakeWebDriver implements CarriesOutWebRequests {
  _FakeWebDriver(this.onSend);

  final Outcome<WebResponse> Function(GrantedRequest request) onSend;

  @override
  Future<Outcome<WebResponse>> carryOutWebRequest(
    GrantedRequest request,
  ) async => onSend(request);
}

/// A [WritesReplyRequests] that draws exactly one POST to [to]'s
/// address for [content]'s text, and reads the id a fake response names.
final class _FakeWebAddressReplies
    implements WritesReplyRequests<RepliesUnderWebAddress> {
  const _FakeWebAddressReplies();

  @override
  List<ProposedRequest> draw(
    RepliesUnderWebAddress to,
    TrajectoryId trajectory,
    ReplyContent content,
  ) => [
    ProposedRequest.change(
      to.prefix.origin,
      method: ChangingMethod.post,
      path: WebPath.parse(to.prefix.pathPrefix.value)!,
      body: RequestBody(content.text.value, ContentType.textPlain),
    ),
  ];

  @override
  Outcome<ServerAssignedMessageId> posted(WebResponse response) =>
      _postedId(response);
}

/// A [WritesPinnedBodyReplyRequests] for [addresses] that draws [content]'s
/// text as one message.
final class _FakePinnedBodyReplies implements WritesPinnedBodyReplyRequests {
  const _FakePinnedBodyReplies(this.addresses);

  @override
  final Set<({Origin origin, WebPath path})> addresses;

  @override
  List<ReplyText> draw(
    RepliesWithPinnedBodyFields to,
    TrajectoryId trajectory,
    ReplyContent content,
  ) => [content.text];

  @override
  Outcome<ServerAssignedMessageId> posted(WebResponse response) =>
      _postedId(response);
}

final _slackPostMessage = (
  origin: Origin.parse('https://slack.com')!,
  path: WebPath.parse('/api/chat.postMessage')!,
);

/// A Slack-shaped endpoint pinned to [channel], text in `text`.
RepliesWithPinnedBodyFields _slackChannel(String channel) =>
    RepliesWithPinnedBodyFields.at(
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
/// airlock reads its own history. A refusal of an undecided entry fails
/// the test, since none of these tests writes one.
List<AirlockDecisionOnAction> _decisions(Directory journalDir) => [
  for (final entry in _entries(journalDir))
    if (utf8
        .decode(entry, allowMalformed: true)
        .startsWith('${AirlockDecisionOnAction.kind}\n'))
      switch (AirlockDecisionEntry.readFromHistory(_bodyOf(entry))) {
        final AirlockDecisionOnAction decision => decision,
        final AirlockRefusalOfUndecidedEntry refusal => throw StateError(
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
        'rules-version',
        'event-admitted-to-mission',
        'users-assigned-to-trajectory',
        ActionProposedByAgentLoop.kind,
        AirlockDecisionOnAction.kind,
        outcomeOfProposedActionKind,
        fileRequestGrantedKind,
      ],
      // The logbook checks the assigned users are real: this process's own
      // uid stands in for the loop user, so it may write on the trajectory.
      uidOf: (user) => switch (user) {
        'loop-1' => UserId.parse(_realUid),
        'suit-1' => UserId.parse(_realUid + 1),
        _ => null,
      },
    );
    on = await _OnLogbook.open(LogbookWriter(harness.socketPath));
  });

  tearDown(() async {
    await harness.stop();
  });

  Airlock airlock() => Airlock(
    LogbookClient(harness.socketPath),
    entryOn: (trajectory, entry) async =>
        const NothingRan('no entries in these tests'),
  );

  /// A trajectory on [a], with one [_FakeWebDriver] sending back [onSend].
  /// No file driver: an allowed `Reads`/`Writes` takes the grant path
  /// whenever [suitIsServing] says so (every suit, by default), so `files`
  /// is never reached regardless of what it holds.
  Trajectory path(
    Airlock a, {
    Outcome<WebResponse> Function(GrantedRequest request)? onSend,
    WritesReplyRequests<RepliesUnderWebAddress>? webAddressReplies,
    PinnedBodyReplyWriters? pinnedBodyReplies,
  }) => Trajectory(
    id: on.trajectory,
    drivers: (
      files: null,
      programs: null,
      web: _FakeWebDriver(
        onSend ?? (request) => const NothingRan('no onSend given'),
      ),
      model: null,
    ),
    airlock: a,
    suit: _suit,
    suitIsServing: (_) => true,
    webAddressReplies: webAddressReplies,
    pinnedBodyReplies: pinnedBodyReplies,
  );

  /// A [ProposesActions] for one action at [place] on [trajectory], decided
  /// under [rulings] and carried out through the trajectory's own
  /// `consider`.
  ProposesActions at(
    Trajectory trajectory,
    int place, {
    _Rulings rulings = const _Rulings(),
    ReplyEndpointWithWriter? reply,
  }) => _DirectLink(on, trajectory, place, rulings, reply);

  test('a run writes one decision and one result entry', () async {
    final a = airlock();
    // Not a read or write: an allowed one takes the file grant path, which
    // writes no result of its own.
    final run = Executable(ProgramName.parse('dart')!)
        .run<Outcome<ExecResult>>(const Args([]), then: Done.new);

    // Reads the same Logbook the harness's service has open — a second
    // Logbook.open on this directory, in this process, is refused.
    int intactCount() => switch (harness.logbook.check()) {
      Intact(:final count) => count,
      final other => fail('logbook not intact: $other'),
    };
    final before = intactCount();

    await run.next(at(path(a), 1));

    // The proposal, its decision and its result, in that order.
    expect(intactCount() - before, 3);
    final kinds = [
      for (final entry in _entries(harness.journalDir))
        utf8.decode(entry, allowMalformed: true).split('\n').first,
    ];
    expect(kinds.sublist(kinds.length - 3), [
      ActionProposedByAgentLoop.kind,
      AirlockDecisionOnAction.kind,
      outcomeOfProposedActionKind,
    ]);
  });

  test('an allowed Reads writes a file-request-granted entry extending the '
      "decision's chain, not a result", () async {
    final trajectory = path(airlock());
    final decided = await _decide(
      on,
      jsonEncode({
        'program': 'read',
        'place': [0, 0, 2],
        'input': 'a.txt',
      }),
    );
    await trajectory.consider(decided);

    final rawEntries = _entries(harness.journalDir);
    final lines = rawEntries.map(utf8.decode).toList();
    final named = lines.where(
      (l) => l.contains('"proposed":"${decided.proposed.hex}"'),
    );
    // The grant is the only entry naming this proposal: no
    // outcome-of-proposed-action follows it from this service.
    expect(named, hasLength(1));
    final grantLine = named.single;
    expect(grantLine, startsWith('$fileRequestGrantedKind\n'));
    final body = JsonObject.decode(grantLine.substring(grantLine.indexOf('{')));
    expect(body.string('proposed'), decided.proposed.hex);
    expect(body.object('request').string('kind'), 'read');
    expect(body.object('request').string('path'), 'a.txt');
    // The grant's own `previous` line names the decision it extends,
    // not some other tip: reading only the body (as above) can't catch
    // a grant chained to the wrong entry.
    final decisionIndex = lines.indexWhere(
      (l) => l.startsWith('${AirlockDecisionOnAction.kind}\n'),
    );
    final decisionHash = ObjectId.of(rawEntries[decisionIndex]);
    expect(grantLine.split('\n')[1], decisionHash.hex);
  });

  test("a Writes grant names the written file's path and text, same shape "
      'file_driver already reads', () async {
    final trajectory = path(airlock());
    final decided = await _decide(
      on,
      jsonEncode({
        'program': 'write',
        'place': [0, 0, 3],
        'input': {'path': 'notes/b.txt', 'text': 'hello'},
      }),
    );
    await trajectory.consider(decided);

    final rawEntries = _entries(harness.journalDir);
    final lines = rawEntries.map(utf8.decode).toList();
    final grantLine = lines.firstWhere(
      (l) => l.contains('"proposed":"${decided.proposed.hex}"'),
    );
    expect(grantLine, startsWith('$fileRequestGrantedKind\n'));
    final body = JsonObject.decode(grantLine.substring(grantLine.indexOf('{')));
    expect(body.object('request').string('kind'), 'write');
    expect(body.object('request').object('file').string('path'), 'notes/b.txt');
    expect(body.object('request').object('file').string('text'), 'hello');
    final decisionIndex = lines.indexWhere(
      (l) => l.startsWith('${AirlockDecisionOnAction.kind}\n'),
    );
    final decisionHash = ObjectId.of(rawEntries[decisionIndex]);
    expect(grantLine.split('\n')[1], decisionHash.hex);
  });

  test('a denied Reads writes an outcome-of-proposed-action entry, so the loop '
      'waiting on it is answered', () async {
    final trajectory = path(airlock());
    final decided = await _decide(
      on,
      jsonEncode({
        'program': 'read',
        'place': [0, 0, 4],
        'input': 'a.txt',
      }),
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
    expect(resultLine, startsWith('$outcomeOfProposedActionKind\n'));
    final body = JsonObject.decode(
      resultLine.substring(resultLine.indexOf('{')),
    );
    expect(body.object('result').string('kind'), 'nothingRan');
  });

  test('a decision entry for a FetchesFromWeb reach names its origin and '
      'sign-in, allowed or denied, each on a chain of its own', () async {
    final origin = Origin.parse('https://smba.trafficmanager.net')!;
    final a = airlock();

    Action<Object?> send(SignIn? signIn) =>
        Program.fetch.run<Outcome<WebResponse>>(
          WebFetch(origin, keep: BodyToKeep.none, signIn: signIn),
          then: Done.new,
        );

    await send(_signIn)
        .next(at(path(a, onSend: (r) => Ran(_successful(201))), 1));
    await send(null)
        .next(at(path(a), 2, rulings: _Rulings.refusing('no sign-in')));

    final decisions = _decisions(harness.journalDir);
    expect(decisions, hasLength(2));
    expect(
      decisions[0].decision,
      isA<AllowedFetch>()
          .having((f) => f.granted.fetch.origin, 'origin', origin)
          .having((f) => f.granted.fetch.signIn, 'signIn', _signIn),
    );
    expect(
      decisions[1].decision,
      isA<Deny>().having(
        (d) => d.reach,
        'reach',
        isA<FetchesFromWeb>()
            .having((f) => f.origin, 'origin', origin)
            .having((f) => f.signIn, 'signIn', isNull),
      ),
    );
    // Each decision is its own chain: a decision never continues another
    // entry's chain. Its result does continue it.
    final decisionLines = _entries(harness.journalDir)
        .map(utf8.decode)
        .where((l) => l.startsWith('${AirlockDecisionOnAction.kind}\n'));
    expect(decisionLines, everyElement(contains('\n-\n')));
  });

  test('an outcome for a FetchesFromWeb carries the created id, when there is '
      'one, and the refusal, when there is one', () async {
    final origin = Origin.parse('https://smba.trafficmanager.net')!;
    final a = airlock();

    Action<Object?> send() => Program.fetch.run<Outcome<WebResponse>>(
      WebFetch(origin, keep: BodyToKeep.none, signIn: _signIn),
      then: Done.new,
    );

    await send().next(
      at(path(a, onSend: (r) => Ran(_successful(201, created: 'abc-123'))), 1),
    );
    await send().next(at(path(a, onSend: (r) => Ran(_successful(201))), 2));
    await send().next(
      at(
        path(
          a,
          onSend: (r) => Ran(_unsuccessful(400, refusedBecause: 'error.code')),
        ),
        3,
      ),
    );

    final responses = _entries(harness.journalDir)
        .map(utf8.decode)
        .where((l) => l.startsWith('$outcomeOfProposedActionKind\n'))
        .map((l) => JsonObject.decode(l.substring(l.indexOf('{'))))
        .map((body) => body.object('result').object('output'))
        .toList();
    expect(
      responses,
      contains(
        predicate<JsonObject>(
          (r) => r.integer('status') == 201 && r.string('created') == 'abc-123',
        ),
      ),
    );
    expect(
      responses,
      contains(
        predicate<JsonObject>(
          (r) =>
              r.integer('status') == 201 && r.stringOrNull('created') == null,
        ),
      ),
    );
    expect(
      responses,
      contains(
        predicate<JsonObject>(
          (r) =>
              r.integer('status') == 400 &&
              r.string('refusedBecause') == 'error.code',
        ),
      ),
    );
  });

  test('an outcome for a FetchesFromWeb carries the sites it was redirected '
      'to and its kept body', () async {
    final origin = Origin.parse('https://smba.trafficmanager.net')!;
    final movedTo = Origin.parse('https://moved.example')!;
    final a = airlock();
    final ok = switch (ResponseStatus.parse(200)) {
      final SuccessfulStatus status => status,
      _ => throw StateError('200 is a 2xx'),
    };

    await Program.fetch
        .run<Outcome<WebResponse>>(
          WebFetch(origin, keep: BodyToKeep.text, signIn: _signIn),
          then: Done.new,
        )
        .next(
          at(
            path(
              a,
              onSend: (r) => Ran(
                SuccessfulResponse(
                  ok,
                  body: const TextBody('hello'),
                  redirects: [movedTo],
                ),
              ),
            ),
            1,
          ),
        );

    final lines = _entries(harness.journalDir).map(utf8.decode).toList();
    final resultLine = lines.firstWhere(
      (l) => l.startsWith('$outcomeOfProposedActionKind\n'),
    );
    final body = JsonObject.decode(
      resultLine.substring(resultLine.indexOf('{')),
    );
    final output = body.object('result').object('output');
    expect(output.strings('redirects'), ['https://moved.example']);
    final responseBody = output.object('body');
    expect(responseBody.string('kind'), 'text');
    expect(responseBody.string('text'), 'hello');
  });

  test('a result answering a proposed action is outcomeOfProposedAction, '
      'not a human line', () async {
    final trajectory = path(airlock());
    final decided = await _decide(
      on,
      jsonEncode({
        'program': 'start',
        'executable': 'dart',
        'place': [0, 0, 1],
        'input': {'args': <String>[]},
      }),
    );
    await trajectory.consider(decided);

    final lines = _entries(harness.journalDir).map(utf8.decode).toList();
    final resultLine = lines.firstWhere(
      (l) => l.contains('"proposed":"${decided.proposed.hex}"'),
    );
    expect(resultLine, startsWith('$outcomeOfProposedActionKind\n'));
    expect(resultLine, isNot(contains('starts')));
  });

  test('writeRefusal answers an entry this package never decided with a deny '
      'on it, then NothingRan extending that deny', () async {
    final stored = await on.propose(
      jsonEncode({'program': 'read', 'place': 'not a place', 'input': 'x'}),
    );
    final record = (id: on.trajectory, suit: _suit, reply: null);
    final refusal = switch (ProposalToDecide.read(stored, record)) {
      final NotAProposalToDecide notAProposal => notAProposal.refused(),
      ProposalToDecide() => throw StateError('the test proposal read'),
    };

    await airlock().writeRefusal(refusal);

    final entries = _entries(harness.journalDir);
    final denial = entries.singleWhere(
      (e) => utf8
          .decode(e, allowMalformed: true)
          .startsWith('${AirlockDecisionOnAction.kind}\n'),
    );
    expect(AirlockDecisionEntry.readFromHistory(_bodyOf(denial)), refusal);
    final outcome = utf8.decode(
      entries.singleWhere(
        (e) => utf8
            .decode(e, allowMalformed: true)
            .startsWith('$outcomeOfProposedActionKind\n'),
      ),
    );
    expect(
      outcome,
      startsWith('$outcomeOfProposedActionKind\n${ObjectId.of(denial).hex}\n'),
    );
    final read = readOutcomeOfProposedAction(_bodyText(outcome));
    expect(read!.proposed, refusal.entry);
    expect(Program.read.outcomeFromJson(read.result), isA<NothingRan>());
  });

  test('an allowed reply to an endpoint under a web address posts through '
      "the trajectory's writer for it, as the granted sign-in", () async {
    final endpoint = RepliesUnderWebAddress(
      AddressPrefix.of(
        Origin.parse('https://smba.trafficmanager.net')!,
        PathPrefix.parse('/v3/conversations/c/activities/')!,
      ),
    );
    const writer = _FakeWebAddressReplies();
    final trajectory = path(
      airlock(),
      webAddressReplies: writer,
      onSend: (request) {
        expect(request.proposed.signIn, _signIn);
        return Ran(_successful(200, created: 'msg-1'));
      },
    );

    final run = Program.replyToOwnConversation
        .run<Outcome<List<PostedMessage>>>(
          ReplyContent(text: ReplyText.parse('hi')!),
          then: Done.new,
        );
    final sent = await run.next(
      at(trajectory, 1, reply: UnderWebAddressWithWriter(endpoint, writer)),
    );
    expect(
      sent,
      isA<Done<Outcome<List<PostedMessage>>>>().having(
        (d) => d.value,
        'value',
        isA<Ran<List<PostedMessage>>>().having((r) => r.output, 'output', [
          PostedUnderWebAddress.answering(
            endpoint,
            ServerAssignedMessageId.parse('msg-1')!,
          ),
        ]),
      ),
    );
  });

  test('an allowed reply with no writer on this trajectory for its endpoint '
      'runs nothing, as this machine cannot run it', () async {
    final endpoint = _slackChannel('C1234567');
    // Decided with a writer, as the service's own writers would draw it,
    // but the trajectory carrying it out has none for this endpoint.
    final trajectory = path(airlock());

    final run = Program.replyToOwnConversation
        .run<Outcome<List<PostedMessage>>>(
          ReplyContent(text: ReplyText.parse('hi')!),
          then: Done.new,
        );
    final sent = await run.next(
      at(
        trajectory,
        1,
        reply: PinnedBodyWithWriter(
          endpoint,
          _FakePinnedBodyReplies({_slackPostMessage}),
        ),
      ),
    );
    expect(
      sent,
      isA<Done<Outcome<List<PostedMessage>>>>().having(
        (d) => d.value,
        'value',
        isA<NothingRan>().having(
          (n) => n.why,
          'why',
          contains('this machine cannot run'),
        ),
      ),
    );
  });

  test('an allowed reply to a pinned-body endpoint sends exactly its pins '
      "and the writer's text, as the granted sign-in", () async {
    final endpoint = _slackChannel('C1234567');
    final writer = _FakePinnedBodyReplies({_slackPostMessage});
    final sentBodies = <Object?>[];
    final trajectory = path(
      airlock(),
      pinnedBodyReplies: PinnedBodyReplyWriters.of([writer]),
      onSend: (request) {
        expect(request.proposed.signIn, _signIn);
        sentBodies.add(jsonDecode(request.proposed.body!.text));
        return Ran(_successful(200, created: 'msg-2'));
      },
    );

    final run = Program.replyToOwnConversation
        .run<Outcome<List<PostedMessage>>>(
          ReplyContent(text: ReplyText.parse('hi')!),
          then: Done.new,
        );
    final sent = await run.next(
      at(trajectory, 1, reply: PinnedBodyWithWriter(endpoint, writer)),
    );
    expect(sentBodies, [
      {'channel': 'C1234567', 'text': 'hi'},
    ]);
    expect(
      sent,
      isA<Done<Outcome<List<PostedMessage>>>>().having(
        (d) => d.value,
        'value',
        isA<Ran<List<PostedMessage>>>().having((r) => r.output, 'output', [
          PostedWithPinnedBodyFields.answering(
            endpoint,
            ServerAssignedMessageId.parse('msg-2')!,
          ),
        ]),
      ),
    );
  });

  test('PinnedBodyReplyWriters.of refuses two writers that claim one address, '
      'and accepts two that claim different paths on one origin', () {
    // Two writers for one address: the airlock could not pick.
    expect(
      PinnedBodyReplyWriters.of([
        _FakePinnedBodyReplies({_slackPostMessage}),
        _FakePinnedBodyReplies({_slackPostMessage}),
      ]),
      isNull,
    );

    // Meta's case: WhatsApp and Messenger share an origin, different
    // paths — distinct addresses, so both writers may coexist.
    final graph = Origin.parse('https://graph.facebook.com')!;
    final whatsApp = _FakePinnedBodyReplies({
      (origin: graph, path: WebPath.parse('/v20.0/messages')!),
    });
    final messenger = _FakePinnedBodyReplies({
      (origin: graph, path: WebPath.parse('/v20.0/me/messages')!),
    });
    final writers = PinnedBodyReplyWriters.of([whatsApp, messenger]);
    expect(writers, isNotNull);

    RepliesWithPinnedBodyFields at(String path, String pin) =>
        RepliesWithPinnedBodyFields.at(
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

/// Proposes one action straight through a real [Trajectory]'s own
/// `consider`: builds the program's own proposal body, decides it under
/// [rulings] exactly as `runAirlockService` would, and reads the outcome
/// [Trajectory.results] publishes for it. Good for one action: one link is
/// built per call to `at`.
final class _DirectLink implements ProposesActions {
  const _DirectLink(
    this.on,
    this.trajectory,
    this.place,
    this.rulings,
    this.reply,
  );

  final _OnLogbook on;
  final Trajectory trajectory;
  final int place;
  final _Rulings rulings;
  final ReplyEndpointWithWriter? reply;

  @override
  Future<Outcome<O>> propose<I, O extends Object>(
    Program<I, O> program,
    I input,
  ) async {
    final decided = await _decide(
      on,
      program.proposal(input, at: ProposedForTheModelCall.at(place)),
      rulings: rulings,
      reply: reply,
    );
    final result = trajectory.results.firstWhere(
      (r) => r.decision.proposed == decided.proposed,
    );
    await trajectory.consider(decided);
    // cast-ok: the stream type-erases to Outcome<Object>, but this entry
    // is the one `consider` just wrote for `program`, so its outcome is
    // always an Outcome<O>.
    return (await result).result as Outcome<O>;
  }
}
