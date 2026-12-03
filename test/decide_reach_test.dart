// `decideReach` (lib/src/decide_reach.dart) is what bin/airlock_service.dart
// actually decides with in production — these tests exercise it directly,
// not a fake that grants everything under `/` (airlock-api-b3's finding on
// PR #23).
import 'dart:typed_data';

import 'package:is_airlock/is_airlock.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show RepliesUnderWebAddress, ReplyContent, ReplyEndpoint, ReplyText;
import 'package:is_shapes/is_shapes.dart' show PersonAccounts;
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart' show SignIn;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart'
    show AddressPrefix, Origin, PathPrefix, WebPath;
import 'package:test/test.dart';

import 'fake_ids.dart';

final _trajectory = fakeTrajectoryId(Uint8List.fromList([1, 2, 3]));
final _site = Origin.parse('https://api.example')!;
final _otherSite = Origin.parse('https://other.example')!;
final _signIn = SignIn.parse('cam-teams')!;
final _startingSignIn = ModelSignInName.parse('starting-sign-in')!;
final _startingModel = ModelAndSignIn(
  signIn: _startingSignIn,
  model: ModelName.parse('claude-opus-5-5')!,
);
final _rulesEntry = fakeEntryId(Uint8List.fromList([9, 9, 9]));

/// [GrantsReaches.decide], for a one-off call that doesn't need its own
/// instance: [trajectory]'s own replyEndpoint and address, when given, are
/// recorded before deciding, exactly as `runAirlockService`'s
/// `onTrajectoryStarted` would, and [version] is noted exactly as
/// `onRulesVersion` would.
Decision decideReach(
  TrajectoryId trajectory,
  Reach reach,
  TrajectoryMakeup makeup, {
  RulesVersion? version,
  ReplyEndpoint? replyEndpoint,
}) {
  final grants = GrantsReaches();
  grants.noteTrajectoryStart(
    trajectory,
    at: null,
    replyEndpoint: replyEndpoint,
  );
  if (version != null) grants.noteRulesVersion(version);
  return grants.decide(trajectory, reach, makeup);
}

TrajectoryMakeup _makeup({Iterable<ProgramName> programsItMayRun = const []}) =>
    TrajectoryMakeup.of(
      programsNetwork: ProgramsNetwork.noNetworkOfTheirOwn,
      programsItMayRun: programsItMayRun,
      programsItNeeds: const [],
      givenTools: const [],
    )!;

RulesVersion _rulesVersion({
  Iterable<Rule> rules = const [],
  ModelAndSignIn? startingModel,
}) => RulesVersion(
  _rulesEntry,
  RulesTable.of(
    startingModel: startingModel ?? _startingModel,
    people: PersonAccounts.of(const {}),
    rules: rules,
  )!,
);

int _nameCounter = 0;
RuleName _ruleName() => RuleName.parse('rule-${_nameCounter++}')!;

MayFetch _fetchRow(GrantToFetch grant) =>
    MayFetch(name: _ruleName(), where: const Anywhere(), grant: grant);

MayMakeWebRequests _webRequestsRow(GrantToMakeWebRequests grant) =>
    MayMakeWebRequests(name: _ruleName(), where: const Anywhere(), grant: grant);

GrantToMakeWebRequests _grantRequestsTo(Origin origin, String prefix) =>
    GrantToMakeWebRequests(
      ToAddressesUnder(AddressPrefix.of(origin, PathPrefix.parse(prefix)!)),
      GoesAsSignIn(_signIn),
    );

ProposedRequest _requestTo(Origin origin, String path) =>
    ProposedRequest(origin, path: WebPath.parse(path)!, signIn: _signIn);

void main() {
  group('decideReach: MakesWebRequests', () {
    test(
      'grants one path prefix per request, under the rule\'s own prefix, '
      'not the whole site',
      () {
        final version = _rulesVersion(
          rules: [_webRequestsRow(_grantRequestsTo(_site, '/v1/things/'))],
        );
        final decision = decideReach(
          _trajectory,
          MakesWebRequests([
            _requestTo(_site, '/v1/things/'),
            _requestTo(_site, '/v1/things/abc'),
          ]),
          _makeup(),
          version: version,
        );
        expect(decision, isA<Allow>());
        final allow = decision as Allow;
        expect(allow.grantedPathPrefixes, hasLength(2));
        expect(
          allow.grantedPathPrefixes,
          everyElement(PathPrefix.parse('/v1/things/')),
        );
      },
    );

    test(
      'grants each request its own rule\'s prefix, in order — not every '
      "request the first request's prefix",
      () {
        final version = _rulesVersion(
          rules: [
            _webRequestsRow(_grantRequestsTo(_site, '/v1/things/')),
            _webRequestsRow(_grantRequestsTo(_site, '/v2/other/')),
          ],
        );
        final decision = decideReach(
          _trajectory,
          MakesWebRequests([
            _requestTo(_site, '/v1/things/abc'),
            _requestTo(_site, '/v2/other/xyz'),
          ]),
          _makeup(),
          version: version,
        );
        expect(decision, isA<Allow>());
        expect((decision as Allow).grantedPathPrefixes, [
          PathPrefix.parse('/v1/things/'),
          PathPrefix.parse('/v2/other/'),
        ]);
      },
    );

    test('denies the whole reach when any one request is ungranted', () {
      final version = _rulesVersion(
        rules: [_webRequestsRow(_grantRequestsTo(_site, '/v1/things/'))],
      );
      final decision = decideReach(
        _trajectory,
        MakesWebRequests([
          _requestTo(_site, '/v1/things/'),
          _requestTo(_otherSite, '/v1/things/'),
        ]),
        _makeup(),
        version: version,
      );
      expect(decision, isA<Deny>());
      expect((decision as Deny).why, contains('no rule covers it'));
    });

    test('denies with no grants at all', () {
      final decision = decideReach(
        _trajectory,
        MakesWebRequests([_requestTo(_site, '/v1/things/')]),
        _makeup(),
        version: _rulesVersion(),
      );
      expect(decision, isA<Deny>());
    });

    test('denies when no rules version has ever been noted', () {
      final decision = decideReach(
        _trajectory,
        MakesWebRequests([_requestTo(_site, '/v1/things/')]),
        _makeup(),
      );
      expect(decision, isA<Deny>());
      expect((decision as Deny).reason, isA<NoRulesEntry>());
    });
  });

  group('GrantsReaches: ToOwnReplyEndpoint', () {
    RulesVersion version() => _rulesVersion(
      rules: [
        _webRequestsRow(
          GrantToMakeWebRequests(
            ToOwnReplyEndpoint.of([_site])!,
            GoesAsSignIn(_signIn),
          ),
        ),
      ],
    );

    test(
      'grants a reply once the trajectory\'s own replyEndpoint is noted '
      '(infra task 215 — the replyEndpoint:null gap PR #27 left open)',
      () {
        final grants = GrantsReaches();
        grants.noteTrajectoryStart(
          _trajectory,
          at: null,
          replyEndpoint: RepliesUnderWebAddress(
            AddressPrefix.of(_site, PathPrefix.parse('/reply/')!),
          ),
        );
        grants.noteRulesVersion(version());
        final decision = grants.decide(
          _trajectory,
          MakesWebRequests([_requestTo(_site, '/reply/abc')]),
          _makeup(),
        );
        expect(decision, isA<Allow>());
        expect((decision as Allow).grantedPathPrefixes, [
          PathPrefix.parse('/reply/'),
        ]);
      },
    );

    test('denies a reply when no replyEndpoint was ever noted', () {
      final grants = GrantsReaches();
      grants.noteRulesVersion(version());
      final decision = grants.decide(
        _trajectory,
        MakesWebRequests([_requestTo(_site, '/reply/abc')]),
        _makeup(),
      );
      expect(decision, isA<Deny>());
    });

    test(
      'denies a reply to a path outside the noted replyEndpoint\'s prefix',
      () {
        final grants = GrantsReaches();
        grants.noteTrajectoryStart(
          _trajectory,
          at: null,
          replyEndpoint: RepliesUnderWebAddress(
            AddressPrefix.of(_site, PathPrefix.parse('/reply/')!),
          ),
        );
        grants.noteRulesVersion(version());
        final decision = grants.decide(
          _trajectory,
          MakesWebRequests([_requestTo(_site, '/elsewhere/abc')]),
          _makeup(),
        );
        expect(decision, isA<Deny>());
      },
    );
  });

  group('decideReach: RepliesToOwnConversation', () {
    final content = ReplyContent(text: ReplyText.parse('hi')!);
    final endpoint = RepliesUnderWebAddress(
      AddressPrefix.of(_site, PathPrefix.parse('/reply/')!),
    );
    RulesVersion version() => _rulesVersion(
      rules: [
        _webRequestsRow(
          GrantToMakeWebRequests(
            ToOwnReplyEndpoint.of([_site])!,
            GoesAsSignIn(_signIn),
          ),
        ),
      ],
    );

    test(
      'allows the reply, granted the trajectory\'s own endpoint, once it is '
      'noted',
      () {
        final grants = GrantsReaches();
        grants.noteTrajectoryStart(_trajectory, at: null, replyEndpoint: endpoint);
        grants.noteRulesVersion(version());
        final decision = grants.decide(
          _trajectory,
          RepliesToOwnConversation(content),
          _makeup(),
        );
        expect(decision, isA<Allow>());
        final allow = decision as Allow;
        expect(allow.grantedReply, (to: endpoint, asSignIn: _signIn));
        expect(allow.grantedPathPrefixes, isEmpty);
      },
    );

    test('denies a reply when no replyEndpoint was ever noted', () {
      final decision = decideReach(
        _trajectory,
        RepliesToOwnConversation(content),
        _makeup(),
        version: version(),
      );
      expect(decision, isA<Deny>());
    });

    test('denies a reply when no rule grants this endpoint\'s origin', () {
      final decision = decideReach(
        _trajectory,
        RepliesToOwnConversation(content),
        _makeup(),
        version: _rulesVersion(),
        replyEndpoint: endpoint,
      );
      expect(decision, isA<Deny>());
    });
  });

  group('decideReach: FetchesFromWeb', () {
    test('grants the rule\'s own prefix, not the whole site', () {
      final version = _rulesVersion(
        rules: [
          _fetchRow(
            GrantToFetch(
              FromAddressesUnder(AddressPrefix.of(_site, PathPrefix.parse('/docs/')!)),
              GoesAsSignIn(_signIn),
            ),
          ),
        ],
      );
      final decision = decideReach(
        _trajectory,
        FetchesFromWeb(
          WebFetch(
            _site,
            path: WebPath.parse('/docs/page')!,
            keep: BodyToKeep.none,
            signIn: _signIn,
          ),
        ),
        _makeup(),
        version: version,
      );
      expect(decision, isA<Allow>());
      expect(
        (decision as Allow).grantedPathPrefixes,
        [PathPrefix.parse('/docs/')],
      );
    });

    test('denies a fetch under no matching grant', () {
      final decision = decideReach(
        _trajectory,
        FetchesFromWeb(
          WebFetch(_otherSite, keep: BodyToKeep.none, signIn: _signIn),
        ),
        _makeup(),
        version: _rulesVersion(),
      );
      expect(decision, isA<Deny>());
    });

    test(
      'a FromPathsMatching grant passes on the matched read\'s own '
      'prefix, not the whole site (airlock_api#45)',
      () {
        final pattern = PathPattern.parse(
          '/v1.0/drives/D/items/F:/{name}:/content',
        )!;
        final version = _rulesVersion(
          rules: [
            _fetchRow(
              GrantToFetch(
                FromPathsMatching.of(_site, [pattern])!,
                GoesAsSignIn(_signIn),
              ),
            ),
          ],
        );

        final matched = decideReach(
          _trajectory,
          FetchesFromWeb(
            WebFetch(
              _site,
              path: WebPath.parse(
                '/v1.0/drives/D/items/F:/a.docx:/content',
              )!,
              keep: BodyToKeep.none,
              signIn: _signIn,
            ),
          ),
          _makeup(),
          version: version,
        );
        expect(matched, isA<Allow>());
        expect((matched as Allow).grantedPathPrefixes, [
          PathPrefix.parse('/v1.0/drives/D/items/F:/a.docx:/'),
        ]);

        final unmatched = decideReach(
          _trajectory,
          FetchesFromWeb(
            WebFetch(
              _site,
              path: WebPath.parse('/v1.0/drives/D/items/OTHER/content')!,
              keep: BodyToKeep.none,
              signIn: _signIn,
            ),
          ),
          _makeup(),
          version: version,
        );
        expect(unmatched, isA<Deny>());
      },
    );
  });

  group('decideReach: other reaches', () {
    test(
      'Reads/Writes are denied outright: no file driver to carry them out '
      'yet (issue #65, J4), with no rule actually consulted — this reason '
      'and attribution are what agent_loop reads off the logbook, so a '
      'bare isA<Deny>() would pass just as well for an unrelated denial',
      () {
        final makeup = _makeup();
        final reads = decideReach(_trajectory, Reads(RelativePath.root), makeup);
        expect(reads, isA<Deny>());
        expect((reads as Deny).why, 'no file driver on this machine');
        expect(reads.by, DecidedBy.rules);

        final writes = decideReach(
          _trajectory,
          Writes(FileText(RelativePath.root, '')),
          makeup,
        );
        expect(writes, isA<Deny>());
        expect((writes as Deny).why, 'no file driver on this machine');
        expect(writes.by, DecidedBy.rules);
      },
    );

    test(
      'Starts is granted for a program the makeup lists in programsItMayRun',
      () {
        final makeup = _makeup(
          programsItMayRun: [ProgramName.parse('teams-reply-drawing')!],
        );
        expect(
          decideReach(
            _trajectory,
            Starts(ProgramName.parse('teams-reply-drawing')!, const Args([])),
            makeup,
          ),
          isA<Allow>(),
        );
      },
    );

    test(
      'Starts is denied, naming the program, for a program not in '
      'programsItMayRun',
      () {
        final makeup = _makeup(
          programsItMayRun: [ProgramName.parse('teams-reply-drawing')!],
        );
        final decision = decideReach(
          _trajectory,
          Starts(ProgramName.parse('dart')!, const Args([])),
          makeup,
        );
        expect(decision, isA<Deny>());
        expect((decision as Deny).why, contains('dart'));
      },
    );

    test(
      'CallsTheModel always goes out as the rules\' starting model today '
      '(task 128: no module writes a settings choice yet)',
      () {
        final version = _rulesVersion(
          startingModel: ModelAndSignIn(
            signIn: ModelSignInName.parse('cam-teams')!,
            model: ModelName.parse('claude-opus-5-5')!,
          ),
        );
        final decision = decideReach(
          _trajectory,
          CallsTheModel(
            ModelCallNamingRequestEntry(request: fakeEntryId(Uint8List.fromList([1]))),
          ),
          _makeup(),
          version: version,
        );
        expect(decision, isA<Allow>());
        final allow = decision as Allow;
        expect(allow.grantedCall, isA<CallGoesAsStartingModel>());
        final granted = allow.grantedCall as CallGoesAsStartingModel;
        expect(granted.settings.signIn.name, 'cam-teams');
      },
    );
  });
}
