import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_airlock/is_airlock.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart';
import 'package:is_logbook/is_logbook.dart' show Intact, ObjectId;
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart' show SignIn;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart'
    show AddressPrefix, Origin, PathPrefix, WebPath;
import 'package:test/test.dart';

import 'fake_ids.dart';
import 'logbook_service_harness.dart';

/// `/`, the prefix every test here grants a web request or fetch under:
/// none of them test partial-site grants, only that a grant reaches the
/// driver at all.
final _wholeSite = PathPrefix.parse('/')!;

/// What a fake `decide` names as having allowed a reach, standing in for a
/// real rules-table row: this file's `rules` is a bare [String], never a
/// real [RulesTable], so there is no real row to name.
final _fakeRow = AllowedByRow(
  RuleName.parse('fake-row')!,
  rules: fakeEntryId(Uint8List.fromList([0])),
);

/// A trajectory id, as the hash of some entry that started it. [seed]
/// stands in for that entry's bytes; this test never reads a trajectory id
/// back to anything, so what it hashes doesn't matter, only that it's
/// stable.
TrajectoryId _id(String seed) =>
    fakeTrajectoryId(Uint8List.fromList(utf8.encode(seed)));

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
  @override
  List<ProposedRequest> draw(
    RepliesUnderWebAddress to,
    TrajectoryId trajectory,
    ReplyContent content,
  ) => [
    ProposedRequest(
      to.prefix.origin,
      method: Method.post,
      path: WebPath.parse(to.prefix.pathPrefix.value)!,
      body: content.text.value,
    ),
  ];

  @override
  Outcome<ServerAssignedMessageId> posted(WebResponse response) =>
      switch (response.created) {
        final String id? => Ran(ServerAssignedMessageId.parse(id)!),
        null => const NothingRan('no id in the response'),
      };
}

/// A [WritesPinnedBodyReplyRequests] that draws exactly one POST to [to]'s
/// address, with the body [bodyFor] gives for [content] — so a test can
/// draw a body that does, or doesn't, admit the endpoint it was granted.
final class _FakePinnedBodyReplies implements WritesPinnedBodyReplyRequests {
  _FakePinnedBodyReplies(
    this.addresses,
    this.bodyFor, {
    this.contentType = 'application/json',
    this.extraHeaders = const {},
  });

  @override
  final Set<({Origin origin, WebPath path})> addresses;

  final String Function(ReplyContent content) bodyFor;
  final String contentType;

  /// Headers beside `content-type`, with its own exact casing: a test can
  /// draw a second name that only folds to `content-type` under
  /// case-insensitive matching, which `ProposedRequest` itself never
  /// refuses.
  final Map<String, String> extraHeaders;

  @override
  List<ProposedRequest> draw(
    RepliesWithPinnedBodyFields to,
    TrajectoryId trajectory,
    ReplyContent content,
  ) => [
    ProposedRequest(
      to.origin,
      method: Method.post,
      path: to.path,
      headers: {'content-type': contentType, ...extraHeaders},
      body: bodyFor(content),
    ),
  ];

  @override
  Outcome<ServerAssignedMessageId> posted(WebResponse response) =>
      switch (response.created) {
        final String id? => Ran(ServerAssignedMessageId.parse(id)!),
        null => const NothingRan('no id in the response'),
      };
}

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

void main() {
  late LogbookServiceHarness harness;

  setUp(() async {
    harness = await LogbookServiceHarness.start([
      'airlock-decision-on-action',
      'airlock-decision-on-web-request',
      'outcome-of-proposed-action',
      'result',
      fileRequestGrantedKind,
    ]);
  });

  tearDown(() async {
    await harness.stop();
  });

  /// A fixed `outcome-of-proposed-action` entry whose result ran to
  /// [modelReplyText], answering a fixed `action-proposed-by-agent-loop`
  /// entry that asked the model: what [recordedOn] gives back regardless
  /// of which entry a test names, good enough for the tests here that
  /// care about the decision/result lines, not about proving a real
  /// chain.
  const modelReplyText = 'a reply';
  final modelProposalId = fakeEntryId(utf8.encode('fake model proposal'));
  final resultBody = jsonEncode({
    'proposed': modelProposalId.hex,
    'result': {'kind': 'ran', 'output': modelReplyText},
  });
  final modelProposalBody = jsonEncode({
    'program': 'model',
    'place': [0, 0],
    'input': {
      'signIn': 'cam-teams',
      'model': 'claude',
      'request': fakeEntryId(utf8.encode('fake model request')).hex,
    },
  });
  /// Grants a [FetchesFromWeb] or [MakesWebRequests] reach the whole site,
  /// under no path restriction; every other reach is allowed with no paths
  /// to grant at all, since only a web reach's grant is ever checked.
  Decision defaultDecide(TrajectoryId trajectory, Reach reach, String rules) =>
      switch (reach) {
        FetchesFromWeb() =>
          Allow(by: _fakeRow, grantedPathPrefixes: [_wholeSite]),
        MakesWebRequests(:final requests) => Allow(
          by: _fakeRow,
          grantedPathPrefixes: List.filled(requests.length, _wholeSite),
        ),
        _ => const Allow.withNoPaths(by: null),
      };

  Airlock<String, int> airlock({
    Decision Function(TrajectoryId trajectory, Reach reach, String rules)? decide,
  }) => Airlock<String, int>(
    LogbookClient(harness.socketPath),
    decide: decide ?? defaultDecide,
    entryOn: (trajectory, entry) async => entry == modelProposalId
        ? Ran((kind: ActionProposedByAgentLoop.kind, body: modelProposalBody))
        : Ran((kind: outcomeOfProposedActionKind, body: resultBody)),
  );

  /// A trajectory on [a], with one [_FakeWebDriver] sending back [onSend].
  /// No file driver: an allowed `Reads`/`Writes` takes the grant path
  /// (task 100) whenever [suitIsServing] says so (every suit, by
  /// default), so `files` is never reached regardless of what it holds.
  Trajectory<String, int> path(
    Airlock<String, int> a, {
    String rules = 'rules',
    Outcome<WebResponse> Function(GrantedRequest request)? onSend,
    WritesReplyRequests<RepliesUnderWebAddress>? webAddressReplies,
    PinnedBodyReplyWriters? pinnedBodyReplies,
    bool Function(Suit suit)? suitIsServing,
  }) => Trajectory<String, int>(
    id: _id('conv-1'),
    drivers: (
      files: null,
      programs: null,
      web: _FakeWebDriver(onSend ?? (request) => const NothingRan('no onSend given')),
      model: null,
    ),
    airlock: a,
    makeup: rules,
    suit: Suit.parse('suit-1')!,
    suitIsServing: suitIsServing ?? (_) => true,
    webAddressReplies: webAddressReplies,
    pinnedBodyReplies: pinnedBodyReplies,
  );

  /// A [ProposesActions] for one action at [place] on [trajectory], driving
  /// a real run through the trajectory's own `consider` — the only way to
  /// reach a result the library produces itself, since its constructor is
  /// private.
  ProposesActions at(Trajectory<String, int> trajectory, int place) =>
      _DirectLink(trajectory, place);

  test('decide delegates to the rules given to it', () async {
    var decided = false;
    final a = airlock(
      decide: (trajectory, reach, rules) {
        decided = true;
        return const Deny(RefusedByPerson('no'));
      },
    );

    final decision = await a.decide(
      _id('conv-1'),
      Reads(RelativePath.root),
      'rules',
    );
    expect(decision, isA<Deny>());
    expect(decided, isTrue);
  });

  test('a run writes one decision and one result entry', () async {
    final a = airlock();
    // Not Program.read/write: an allowed Reads/Writes now takes the file
    // grant path (task 100), which writes no result of its own. Executable
    // still goes through the ordinary decide/carriedOutBy/writeResult path
    // this test means to exercise.
    final run = Executable(ProgramName.parse('dart')!).run<Outcome<ExecResult>>(
      const Args([]),
      then: Done.new,
    );

    await run.next(at(path(a), 1));

    // Reads the same Logbook the harness's service has open — a second
    // Logbook.open on this directory, in this process, is refused.
    final result = harness.logbook.check();
    expect(result, isA<Intact>());
    // The service's own `started` entry, plus the decision and its result.
    expect((result as Intact).count, 3);
  });

  test(
    'an allowed Reads writes a file-request-granted entry extending the '
    "decision's chain, not a result (task 100: a grant is its own path)",
    () async {
      final a = airlock();
      final trajectory = path(a);
      final proposedId = fakeEntryId(utf8.encode('fake proposed for a grant'));

      final received = ActionProposedByAgentLoop.read(
        jsonEncode({'program': 'read', 'place': [0, 0, 2], 'input': 'a.txt'}),
      );
      final proposal = received as ActionProposedByAgentLoop;
      await trajectory.consider(proposal, 1, proposed: proposedId);

      final rawEntries = _entries(harness.journalDir);
      final lines = rawEntries.map(utf8.decode).toList();
      final named = lines.where(
        (l) => l.contains('"proposed":"${proposedId.hex}"'),
      );
      // The grant is the only entry naming this proposal: no
      // outcome-of-proposed-action follows it from this service.
      expect(named, hasLength(1));
      final grantLine = named.single;
      expect(grantLine, startsWith('$fileRequestGrantedKind\n'));
      final body = JsonObject.decode(
        grantLine.substring(grantLine.indexOf('{')),
      );
      expect(body.string('proposed'), proposedId.hex);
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
    },
  );

  test(
    'a Writes grant names the written file\'s path and text, same shape '
    'file_driver already reads',
    () async {
      final a = airlock();
      final trajectory = path(a);
      final proposedId = fakeEntryId(utf8.encode('fake proposed for a write'));

      final received = ActionProposedByAgentLoop.read(
        jsonEncode({
          'program': 'write',
          'place': [0, 0, 3],
          'input': {
            'path': 'notes/b.txt',
            'text': 'hello',
          },
        }),
      );
      final proposal = received as ActionProposedByAgentLoop;
      await trajectory.consider(proposal, 1, proposed: proposedId);

      final rawEntries = _entries(harness.journalDir);
      final lines = rawEntries.map(utf8.decode).toList();
      final grantLine = lines.firstWhere(
        (l) => l.contains('"proposed":"${proposedId.hex}"'),
      );
      expect(grantLine, startsWith('$fileRequestGrantedKind\n'));
      final body = JsonObject.decode(
        grantLine.substring(grantLine.indexOf('{')),
      );
      expect(body.object('request').string('kind'), 'write');
      expect(body.object('request').object('file').string('path'), 'notes/b.txt');
      expect(body.object('request').object('file').string('text'), 'hello');
      final decisionIndex = lines.indexWhere(
        (l) => l.startsWith('${AirlockDecisionOnAction.kind}\n'),
      );
      final decisionHash = ObjectId.of(rawEntries[decisionIndex]);
      expect(grantLine.split('\n')[1], decisionHash.hex);
    },
  );

  test(
    'a denied Reads writes an outcome-of-proposed-action entry, ending the '
    'hang a granted-but-unresulted file action left behind (issue #65, J4)',
    () async {
      final a = airlock(
        decide: (trajectory, reach, rules) => switch (reach) {
          Reads() ||
          Writes() => const Deny(
            RefusedByRules('no file driver on this machine'),
          ),
          _ => const Allow.withNoPaths(by: null),
        },
      );
      final trajectory = path(a);
      final proposedId = fakeEntryId(utf8.encode('fake proposed for a denied read'));

      final received = ActionProposedByAgentLoop.read(
        jsonEncode({'program': 'read', 'place': [0, 0, 4], 'input': 'a.txt'}),
      );
      final proposal = received as ActionProposedByAgentLoop;
      await trajectory.consider(proposal, 1, proposed: proposedId);

      final lines = _entries(harness.journalDir).map(utf8.decode).toList();
      // No file-request-granted entry for this proposal, and critically a
      // result entry really is written — this is what lets agent_loop's
      // Completer for this proposal ever complete.
      final named = lines.where(
        (l) => l.contains('"proposed":"${proposedId.hex}"'),
      );
      expect(named, hasLength(1));
      final decisionLine = lines.firstWhere(
        (l) => l.startsWith('${AirlockDecisionOnAction.kind}\n'),
      );
      expect(decisionLine, contains('deny (by rules): no file driver'));
      final resultLine = named.single;
      expect(resultLine, startsWith('$outcomeOfProposedActionKind\n'));
      final body = JsonObject.decode(
        resultLine.substring(resultLine.indexOf('{')),
      );
      expect(body.object('result').string('kind'), 'nothingRan');
    },
  );

  test(
    'a Decided entry for a FetchesFromWeb reach names the origin and sign-in',
    () async {
      final origin = Origin.parse('https://smba.trafficmanager.net')!;
      final allowed = airlock();
      final denied = airlock(
        decide: (trajectory, reach, rules) =>
            const Deny(RefusedByRules('no sign-in')),
      );

      Action<Object?> send(SignIn? signIn) =>
          Program.fetch.run<Outcome<WebResponse>>(
            WebFetch(origin, keep: BodyToKeep.none, signIn: signIn),
            then: Done.new,
          );

      await send(SignIn.parse('cam-teams')).next(
        at(
          path(allowed, onSend: (r) => const Ran(WebResponse(status: 201))),
          1,
        ),
      );
      await send(null).next(at(path(denied), 2));

      final lines = _entries(harness.journalDir).map(utf8.decode).toList();
      expect(lines, contains(contains('fetches $origin as cam-teams')));
      expect(lines, contains(contains('fetches $origin as no sign-in')));
      // Each decision is its own chain, per Nick's ruling: a decision
      // never continues another entry's chain. Its result does continue
      // it, as recordResult's own doc says.
      final decisionLines = lines.where(
        (l) => l.startsWith('airlock-decision-on-action\n'),
      );
      expect(decisionLines, everyElement(contains('\n-\n')));
    },
  );

  test(
    'a Returned entry for a FetchesFromWeb outcome carries the created id, when there is one',
    () async {
      final origin = Origin.parse('https://smba.trafficmanager.net')!;
      final a = airlock();

      Action<Object?> send() => Program.fetch.run<Outcome<WebResponse>>(
        WebFetch(
          origin,
          keep: BodyToKeep.none,
          signIn: SignIn.parse('cam-teams'),
        ),
        then: Done.new,
      );

      await send().next(
        at(
          path(
            a,
            onSend: (r) =>
                const Ran(WebResponse(status: 201, created: 'abc-123')),
          ),
          1,
        ),
      );
      await send().next(
        at(path(a, onSend: (r) => const Ran(WebResponse(status: 201))), 2),
      );
      await send().next(
        at(
          path(
            a,
            onSend: (r) => const Ran(
              WebResponse(status: 400, refusedBecause: 'error.code'),
            ),
          ),
          3,
        ),
      );

      final resultLines = _entries(
        harness.journalDir,
      ).map(utf8.decode).where((l) => l.startsWith('$outcomeOfProposedActionKind\n'));
      final responses = resultLines
          .map((l) => JsonObject.decode(l.substring(l.indexOf('{'))))
          .map((body) => body.object('result').object('output'))
          .toList();
      expect(
        responses,
        contains(
          predicate<JsonObject>(
            (r) =>
                r.integer('status') == 201 &&
                r.string('created') == 'abc-123',
          ),
        ),
      );
      expect(
        responses,
        contains(
          predicate<JsonObject>(
            (r) => r.integer('status') == 201 && r.stringOrNull('created') == null,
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
    },
  );

  test(
    'a Returned entry for a FetchesFromWeb outcome with no proposal still '
    'carries its redirects and kept body, not just the human line',
    () async {
      final origin = Origin.parse('https://smba.trafficmanager.net')!;
      final a = airlock();
      final redirectedTo = RedirectedTo.of(
        Uri.parse('https://smba.trafficmanager.net/moved'),
      )!;

      Action<Object?> send() => Program.fetch.run<Outcome<WebResponse>>(
        WebFetch(
          origin,
          keep: BodyToKeep.text,
          signIn: SignIn.parse('cam-teams'),
        ),
        then: Done.new,
      );

      await send().next(
        at(
          path(
            a,
            onSend: (r) => Ran(
              WebResponse(
                status: 200,
                body: const TextBody('hello'),
                redirects: [redirectedTo],
              ),
            ),
          ),
          1,
        ),
      );

      final lines = _entries(harness.journalDir).map(utf8.decode).toList();
      final resultLine = lines.firstWhere((l) => l.startsWith('$outcomeOfProposedActionKind\n'));
      final body = JsonObject.decode(resultLine.substring(resultLine.indexOf('{')));
      final output = body.object('result').object('output');
      expect(output.strings('redirects'), [redirectedTo.toString()]);
      final responseBody = output.object('body');
      expect(responseBody.string('kind'), 'text');
      expect(responseBody.string('text'), 'hello');
    },
  );

  test(
    'a result answering a proposed action is outcomeOfProposedAction, '
    'not a human line',
    () async {
      final a = airlock();
      final trajectory = path(a);
      final proposedId = fakeEntryId(utf8.encode('fake proposed'));

      // Not 'read': an allowed Reads now takes the file grant path (task
      // 100), which writes no outcomeOfProposedAction entry at all.
      final received = ActionProposedByAgentLoop.read(
        jsonEncode({
          'program': 'start',
          'executable': 'dart',
          'place': [0, 0, 1],
          'input': {'args': <String>[]},
        }),
      );
      final proposal = received as ActionProposedByAgentLoop;
      await trajectory.consider(proposal, 1, proposed: proposedId);

      final lines = _entries(harness.journalDir).map(utf8.decode).toList();
      final resultLine = lines.firstWhere(
        (l) => l.contains('"proposed":"${proposedId.hex}"'),
      );
      expect(resultLine, startsWith('$outcomeOfProposedActionKind\n'));
      expect(resultLine, isNot(contains('starts')));
    },
  );

  test(
    'writeRejection answers a proposal this package never decided, same '
    'shape as a decided-and-refused result',
    () async {
      final a = airlock();
      final proposedId = fakeEntryId(utf8.encode('fake proposed'));

      await a.writeRejection(proposedId, 'place: not an int');

      final lines = _entries(harness.journalDir).map(utf8.decode).toList();
      final resultLine = lines.firstWhere(
        (l) => l.contains('"proposed":"${proposedId.hex}"'),
      );
      expect(resultLine, startsWith('$outcomeOfProposedActionKind\n'));
      final body = resultLine.substring(resultLine.indexOf('{'));
      final read = readOutcomeOfProposedAction(body);
      expect(read, isNotNull);
      expect(read!.proposed, proposedId);
    },
  );

  test(
    'a ReplyToOwnConversation allowed with a grantedReply posts through '
    'the writer this trajectory has for its endpoint, as the granted '
    'sign-in',
    () async {
      final endpoint = RepliesUnderWebAddress(
        AddressPrefix.of(
          Origin.parse('https://smba.trafficmanager.net')!,
          PathPrefix.parse('/v3/conversations/c/activities/')!,
        ),
      );
      final signIn = SignIn.parse('cam-teams')!;
      final a = airlock(
        decide: (trajectory, reach, rules) => switch (reach) {
          RepliesToOwnConversation() => Allow.toReplyTo(
            endpoint,
            asSignIn: signIn,
            by: _fakeRow,
          ),
          _ => const Allow.withNoPaths(by: null),
        },
      );
      final trajectory = path(
        a,
        webAddressReplies: _FakeWebAddressReplies(),
        onSend: (request) {
          expect(request.proposed.signIn, signIn);
          return const Ran(WebResponse(status: 200, created: 'msg-1'));
        },
      );

      final run = Program.replyToOwnConversation.run<Outcome<List<PostedMessage>>>(
        ReplyContent(text: ReplyText.parse('hi')!),
        then: Done.new,
      );
      final sent = (await run.next(at(trajectory, 1))) as Done<Outcome<List<PostedMessage>>>;
      expect(sent.value, isA<Ran<List<PostedMessage>>>());
      expect(
        (sent.value as Ran<List<PostedMessage>>).output,
        [
          PostedUnderWebAddress.answering(
            endpoint,
            ServerAssignedMessageId.parse('msg-1')!,
          ),
        ],
      );
    },
  );

  test(
    'a ReplyToOwnConversation allowed with no writer for its endpoint '
    'runs nothing, as this machine cannot run it',
    () async {
      final endpoint = RepliesWithPinnedBodyFields.at(
        origin: Origin.parse('https://slack.com')!,
        path: WebPath.parse('/api/chat.postMessage')!,
        pinned: PinnedBodyFields.of({'channel': 'C1234567'})!,
      )!;
      final a = airlock(
        decide: (trajectory, reach, rules) => switch (reach) {
          RepliesToOwnConversation() => Allow.toReplyTo(
            endpoint,
            asSignIn: SignIn.parse('bot-sign-in')!,
            by: _fakeRow,
          ),
          _ => const Allow.withNoPaths(by: null),
        },
      );
      // No pinnedBodyReplies writer passed to path(), so nothing can run this.
      final trajectory = path(a);

      final run = Program.replyToOwnConversation.run<Outcome<List<PostedMessage>>>(
        ReplyContent(text: ReplyText.parse('hi')!),
        then: Done.new,
      );
      final sent = (await run.next(at(trajectory, 1))) as Done<Outcome<List<PostedMessage>>>;
      expect(sent.value, isA<NothingRan>());
      expect(
        (sent.value as NothingRan).why,
        contains('this machine cannot run'),
      );
    },
  );

  test(
    'a ReplyToOwnConversation to a pinned-body endpoint is refused when '
    "the writer's drawn body does not carry its conversation's fields — a "
    'wrong channel, same as an added reply_broadcast would be',
    () async {
      final endpoint = RepliesWithPinnedBodyFields.at(
        origin: Origin.parse('https://slack.com')!,
        path: WebPath.parse('/api/chat.postMessage')!,
        pinned: PinnedBodyFields.of({'channel': 'C1234567'})!,
      )!;
      final signIn = SignIn.parse('bot-sign-in')!;
      final a = airlock(
        decide: (trajectory, reach, rules) => switch (reach) {
          RepliesToOwnConversation() => Allow.toReplyTo(
            endpoint,
            asSignIn: signIn,
            by: _fakeRow,
          ),
          _ => const Allow.withNoPaths(by: null),
        },
      );
      final trajectory = path(
        a,
        pinnedBodyReplies: PinnedBodyReplyWriters.of([
          _FakePinnedBodyReplies(
            {(origin: endpoint.origin, path: endpoint.path)},
            // Wrong channel: the same shape of mistake as a drawing that
            // adds reply_broadcast — a body that doesn't carry this
            // endpoint's own conversation.
            (content) => jsonEncode({
              'channel': 'C_WRONG_CHANNEL',
              'text': content.text.value,
            }),
          ),
        ]),
        onSend: (request) {
          fail('must not send: the drawn body does not admit the endpoint');
        },
      );

      final run = Program.replyToOwnConversation.run<Outcome<List<PostedMessage>>>(
        ReplyContent(text: ReplyText.parse('hi')!),
        then: Done.new,
      );
      final sent = (await run.next(at(trajectory, 1))) as Done<Outcome<List<PostedMessage>>>;
      expect(sent.value, isA<NothingRan>());
      expect(
        (sent.value as NothingRan).why,
        contains("is not the reply endpoint's conversation"),
      );
    },
  );

  test(
    'a ReplyToOwnConversation to a pinned-body endpoint posts when the '
    "writer's drawn body carries its conversation's fields, even with a "
    'charset parameter on content-type',
    () async {
      final endpoint = RepliesWithPinnedBodyFields.at(
        origin: Origin.parse('https://slack.com')!,
        path: WebPath.parse('/api/chat.postMessage')!,
        pinned: PinnedBodyFields.of({'channel': 'C1234567'})!,
      )!;
      final signIn = SignIn.parse('bot-sign-in')!;
      final a = airlock(
        decide: (trajectory, reach, rules) => switch (reach) {
          RepliesToOwnConversation() => Allow.toReplyTo(
            endpoint,
            asSignIn: signIn,
            by: _fakeRow,
          ),
          _ => const Allow.withNoPaths(by: null),
        },
      );
      final trajectory = path(
        a,
        pinnedBodyReplies: PinnedBodyReplyWriters.of([
          _FakePinnedBodyReplies(
            {(origin: endpoint.origin, path: endpoint.path)},
            (content) => jsonEncode({
              'channel': 'C1234567',
              'text': content.text.value,
            }),
            contentType: 'application/json; charset=utf-8',
          ),
        ]),
        onSend: (request) {
          expect(request.proposed.signIn, signIn);
          return const Ran(WebResponse(status: 200, created: 'msg-2'));
        },
      );

      final run = Program.replyToOwnConversation.run<Outcome<List<PostedMessage>>>(
        ReplyContent(text: ReplyText.parse('hi')!),
        then: Done.new,
      );
      final sent = (await run.next(at(trajectory, 1))) as Done<Outcome<List<PostedMessage>>>;
      expect(sent.value, isA<Ran<List<PostedMessage>>>());
      expect(
        (sent.value as Ran<List<PostedMessage>>).output,
        [
          PostedWithPinnedBodyFields.answering(
            endpoint,
            ServerAssignedMessageId.parse('msg-2')!,
          ),
        ],
      );
    },
  );

  test(
    'a ReplyToOwnConversation records StoppedPartway and propagates the '
    "throw when a writer's draw tries to build a request with two headers "
    'that fold to content-type, even though one of them alone would admit '
    'the body — ProposedRequest refuses that itself now, same as any other '
    'driver bug',
    () async {
      final endpoint = RepliesWithPinnedBodyFields.at(
        origin: Origin.parse('https://slack.com')!,
        path: WebPath.parse('/api/chat.postMessage')!,
        pinned: PinnedBodyFields.of({'channel': 'C1234567'})!,
      )!;
      final signIn = SignIn.parse('bot-sign-in')!;
      final a = airlock(
        decide: (trajectory, reach, rules) => switch (reach) {
          RepliesToOwnConversation() => Allow.toReplyTo(
            endpoint,
            asSignIn: signIn,
            by: _fakeRow,
          ),
          _ => const Allow.withNoPaths(by: null),
        },
      );
      final trajectory = path(
        a,
        pinnedBodyReplies: PinnedBodyReplyWriters.of([
          _FakePinnedBodyReplies(
            {(origin: endpoint.origin, path: endpoint.path)},
            (content) => jsonEncode({
              'channel': 'C1234567',
              'text': content.text.value,
            }),
            // The admitted name: on its own, this body and content-type
            // would pass admitsBody.
            contentType: 'application/json',
            // A second name that only folds to `content-type` under
            // case-insensitive matching — `ProposedRequest`'s own
            // constructor refuses building a request with two such names,
            // so `draw` itself throws before this ever reaches `_header`'s
            // match-count defence. An ArgumentError is a bug signal, never
            // caught here (`avoid_catching_errors`): it propagates the same
            // way any other driver throw does.
            extraHeaders: const {
              'Content-Type': 'application/x-www-form-urlencoded',
            },
          ),
        ]),
        onSend: (request) {
          fail('must not send: the request names content-type twice');
        },
      );

      final run = Program.replyToOwnConversation.run<Outcome<List<PostedMessage>>>(
        ReplyContent(text: ReplyText.parse('hi')!),
        then: Done.new,
      );
      await expectLater(run.next(at(trajectory, 1)), throwsArgumentError);

      final lines = _entries(harness.journalDir).map(utf8.decode).toList();
      final resultLine = lines.firstWhere(
        (l) => l.startsWith('$outcomeOfProposedActionKind\n'),
      );
      expect(resultLine, contains('"stoppedPartway"'));
      expect(resultLine, contains('the driver threw'));
    },
  );

  test(
    'PinnedBodyReplyWriters.of refuses two writers that claim one address, '
    'and accepts two that claim different paths on one origin',
    () {
      final slack = _FakePinnedBodyReplies(
        {
          (
            origin: Origin.parse('https://slack.com')!,
            path: WebPath.parse('/api/chat.postMessage')!,
          ),
        },
        (content) => '{}',
      );
      final alsoSlack = _FakePinnedBodyReplies(
        {
          (
            origin: Origin.parse('https://slack.com')!,
            path: WebPath.parse('/api/chat.postMessage')!,
          ),
        },
        (content) => '{}',
      );
      expect(PinnedBodyReplyWriters.of([slack, alsoSlack]), isNull);

      // Meta's case: WhatsApp and Messenger share an origin, different
      // paths — distinct addresses, so both writers may coexist.
      final whatsApp = _FakePinnedBodyReplies(
        {
          (
            origin: Origin.parse('https://graph.facebook.com')!,
            path: WebPath.parse('/v20.0/messages')!,
          ),
        },
        (content) => '{}',
      );
      final messenger = _FakePinnedBodyReplies(
        {
          (
            origin: Origin.parse('https://graph.facebook.com')!,
            path: WebPath.parse('/v20.0/me/messages')!,
          ),
        },
        (content) => '{}',
      );
      final writers = PinnedBodyReplyWriters.of([whatsApp, messenger]);
      expect(writers, isNotNull);
      expect(
        writers!.writerFor(
          RepliesWithPinnedBodyFields.at(
            origin: Origin.parse('https://graph.facebook.com')!,
            path: WebPath.parse('/v20.0/messages')!,
            pinned: PinnedBodyFields.of({'to': '1'})!,
          )!,
        ),
        whatsApp,
      );
      expect(
        writers.writerFor(
          RepliesWithPinnedBodyFields.at(
            origin: Origin.parse('https://graph.facebook.com')!,
            path: WebPath.parse('/v20.0/me/messages')!,
            pinned: PinnedBodyFields.of({'recipient': '1'})!,
          )!,
        ),
        messenger,
      );
    },
  );
}

/// Proposes one action straight through a real [Trajectory]'s own
/// `consider`, the only way to reach a result [Airlock] produces itself
/// (its constructor is private): builds the program's own proposal body,
/// reads it back as an [ActionProposedByAgentLoop] exactly as the real
/// logbook-reading path would, tags it with a made-up [EntryId] unique to
/// this call, and reads the outcome [Trajectory._consider] publishes on
/// [Trajectory.results] for it. Good for one action — one link is built
/// per call to [AirlockTestHelpers.at].
final class _DirectLink implements ProposesActions {
  const _DirectLink(this.trajectory, this.place);

  final Trajectory<String, int> trajectory;
  final int place;

  @override
  Future<Outcome<O>> propose<I, O>(Program<I, O> program, I input) async {
    final body = program.proposal(input, at: ProposedForTheModelCall.at(place));
    final proposal = ActionProposedByAgentLoop.read(body);
    if (proposal is! ActionProposedByAgentLoop) {
      throw StateError('test built an unreadable proposal: $body');
    }
    final proposed = fakeEntryId(utf8.encode('direct-link-$place-$body'));
    final result = trajectory.results.firstWhere(
      (r) => r.decision.proposed == proposed,
    );
    await trajectory.consider(proposal, place, proposed: proposed);
    // cast-ok: the stream type-erases to Outcome<Object?>, but this entry
    // is the one `consider` just wrote for `program`, so its outcome is
    // always an Outcome<O>.
    return (await result).result as Outcome<O>;
  }
}
