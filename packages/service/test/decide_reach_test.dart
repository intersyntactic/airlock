// [GrantsReaches] is what bin/flight_director_service.dart rules with in production:
// these tests call its per-kind rulings directly, under real rules tables,
// rather than a fake that grants everything.
import 'dart:typed_data';

import 'package:is_flight_director_service/is_flight_director_service.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show RepliesUnderWebAddress, ReplyContent, ReplyEndpoint, ReplyText;
import 'package:is_shapes/is_shapes.dart'
    show DecidedBy, PersonAccounts, RuleName;
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart' show SignIn;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart'
    show AddressPrefix, Origin, PathPrefix, WebPath;
import 'package:test/test.dart';

import 'fake_ids.dart';

final _trajectory = fakeTrajectoryId(Uint8List.fromList([1, 2, 3]));
final _admission = fakeEntryId(Uint8List.fromList([4, 5, 6]));
final _site = Origin.parse('https://api.example')!;
final _otherSite = Origin.parse('https://other.example')!;
final _signIn = SignIn.parse('cam-teams')!;
final _startingModel = ModelAndSignIn(
  signIn: ModelSignInName.parse('starting-sign-in')!,
  model: ModelName.parse('claude-opus-5-5')!,
);
final _rulesEntry = fakeEntryId(Uint8List.fromList([9, 9, 9]));

/// A [GrantsReaches] that has read [_trajectory]'s admission, with
/// [makeup] and [replyEndpoint], as `runAirlockService`'s
/// `onTrajectoryStarted` notes it, and [version] when given, as
/// `onRulesVersion` notes it.
GrantsReaches _grants({
  TrajectoryMakeup? makeup,
  RulesVersion? version,
  ReplyEndpoint? replyEndpoint,
}) {
  final grants = GrantsReaches();
  grants.noteTrajectoryStart(
    _trajectory,
    at: null,
    makeup: makeup ?? _makeup(),
    admission: _admission,
    replyEndpoint: replyEndpoint,
  );
  if (version != null) grants.noteRulesVersion(version);
  return grants;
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

RuleName _rule(String name) => RuleName.parse(name)!;

/// The attribution a grant under the row [name] of [_rulesEntry] carries.
AllowedByRow _byRow(String name) =>
    AllowedByRow(_rule(name), rules: _rulesEntry);

MayFetch _fetchRow(String name, GrantToFetch grant) =>
    MayFetch(name: _rule(name), where: const Anywhere(), grant: grant);

MayMakeWebRequests _webRequestsRow(String name, GrantToMakeWebRequests grant) =>
    MayMakeWebRequests(
      name: _rule(name),
      where: const Anywhere(),
      grant: grant,
    );

GrantToMakeWebRequests _grantRequestsTo(Origin origin, String prefix) =>
    GrantToMakeWebRequests(
      ToAddressesUnder(AddressPrefix.of(origin, PathPrefix.parse(prefix)!)),
      GoesAsSignIn(_signIn),
    );

ProposedRequest _postTo(Origin origin, String path) => ProposedRequest.change(
  origin,
  method: ChangingMethod.post,
  path: WebPath.parse(path)!,
  signIn: _signIn,
);

MakesWebRequests _makes(List<ProposedRequest> requests) =>
    MakesWebRequests(ChangingRequests.of(requests)!);

FetchesFromWeb _fetch(Origin origin, String path) => FetchesFromWeb(
  WebFetch(
    origin,
    path: WebPath.parse(path)!,
    keep: BodyToKeep.none,
    signIn: _signIn,
  ),
);

/// [ruling]'s attribution and redirect rule for each of [requests], in
/// order; fails the test when [ruling] refused them.
List<({AllowedByRowOrPerson by, RedirectRule rule})> _grantedBy(
  WebRequestsRuling ruling,
  List<ProposedRequest> requests,
) => switch (ruling) {
  GrantWebRequests(:final ruleFor) => [
    for (final request in requests)
      (by: ruleFor(request).by, rule: ruleFor(request).rule),
  ],
  Refuse(:final reason) => fail('refused: ${reason.why}'),
};

/// The redirect rule that keeps every hop under [prefix] on [origin].
RedirectRule _staysUnder(Origin origin, String prefix) =>
    RedirectsStayUnder(AddressPrefix.of(origin, PathPrefix.parse(prefix)!));

/// A [GrantFetch] under the row [name], following only [rule]'s redirects.
Matcher _fetchGranted(String name, RedirectRule rule) => isA<GrantFetch>()
    .having((g) => g.by, 'by', _byRow(name))
    .having((g) => g.rule, 'rule', rule);

final _refusedNoRowCovers = isA<Refuse>().having(
  (r) => r.reason,
  'reason',
  isA<NoRowCovers>(),
);

void main() {
  group('GrantsReaches.onWebRequests', () {
    test('grants each request under the row that covers it', () {
      final grants = _grants(
        version: _rulesVersion(
          rules: [
            _webRequestsRow('things', _grantRequestsTo(_site, '/v1/things/')),
          ],
        ),
      );
      final requests = [
        _postTo(_site, '/v1/things/'),
        _postTo(_site, '/v1/things/abc'),
      ];
      expect(
        _grantedBy(
          grants.onWebRequests(_trajectory, _makes(requests)),
          requests,
        ),
        [
          (by: _byRow('things'), rule: _staysUnder(_site, '/v1/things/')),
          (by: _byRow('things'), rule: _staysUnder(_site, '/v1/things/')),
        ],
      );
    });

    test("grants each request its own row, in order, not every request the "
        "first request's row", () {
      final grants = _grants(
        version: _rulesVersion(
          rules: [
            _webRequestsRow('v1', _grantRequestsTo(_site, '/v1/things/')),
            _webRequestsRow('v2', _grantRequestsTo(_site, '/v2/other/')),
          ],
        ),
      );
      final requests = [
        _postTo(_site, '/v1/things/abc'),
        _postTo(_site, '/v2/other/xyz'),
      ];
      expect(
        _grantedBy(
          grants.onWebRequests(_trajectory, _makes(requests)),
          requests,
        ),
        [
          (by: _byRow('v1'), rule: _staysUnder(_site, '/v1/things/')),
          (by: _byRow('v2'), rule: _staysUnder(_site, '/v2/other/')),
        ],
      );
    });

    test('refuses the whole reach when any one request is ungranted', () {
      final grants = _grants(
        version: _rulesVersion(
          rules: [
            _webRequestsRow('things', _grantRequestsTo(_site, '/v1/things/')),
          ],
        ),
      );
      expect(
        grants.onWebRequests(
          _trajectory,
          _makes([
            _postTo(_site, '/v1/things/'),
            _postTo(_otherSite, '/v1/things/'),
          ]),
        ),
        _refusedNoRowCovers,
      );
    });

    test('refuses with no rows at all', () {
      final grants = _grants(version: _rulesVersion());
      expect(
        grants.onWebRequests(
          _trajectory,
          _makes([_postTo(_site, '/v1/things/')]),
        ),
        _refusedNoRowCovers,
      );
    });

    test('refuses when no rules version has ever been noted', () {
      final grants = _grants();
      expect(
        grants.onWebRequests(
          _trajectory,
          _makes([_postTo(_site, '/v1/things/')]),
        ),
        isA<Refuse>().having((r) => r.reason, 'reason', isA<NoRulesEntry>()),
      );
    });
  });

  group('GrantsReaches.onWebRequests under ToOwnReplyEndpoint', () {
    RulesVersion version() => _rulesVersion(
      rules: [
        _webRequestsRow(
          'own-endpoint',
          GrantToMakeWebRequests(
            ToOwnReplyEndpoint.of([_site])!,
            GoesAsSignIn(_signIn),
          ),
        ),
      ],
    );
    final endpoint = RepliesUnderWebAddress(
      AddressPrefix.of(_site, PathPrefix.parse('/reply/')!),
    );

    test("grants a request under the trajectory's own reply endpoint", () {
      final grants = _grants(version: version(), replyEndpoint: endpoint);
      final requests = [_postTo(_site, '/reply/abc')];
      expect(
        _grantedBy(
          grants.onWebRequests(_trajectory, _makes(requests)),
          requests,
        ),
        // The endpoint's own prefix, not the row's whole origin.
        [(by: _byRow('own-endpoint'), rule: _staysUnder(_site, '/reply/'))],
      );
    });

    test('refuses when the trajectory has no reply endpoint', () {
      final grants = _grants(version: version());
      expect(
        grants.onWebRequests(
          _trajectory,
          _makes([_postTo(_site, '/reply/abc')]),
        ),
        _refusedNoRowCovers,
      );
    });

    test("refuses a path outside the reply endpoint's prefix", () {
      final grants = _grants(version: version(), replyEndpoint: endpoint);
      expect(
        grants.onWebRequests(
          _trajectory,
          _makes([_postTo(_site, '/elsewhere/abc')]),
        ),
        _refusedNoRowCovers,
      );
    });
  });

  group('GrantsReaches.onReply', () {
    final reply = RepliesToOwnConversation(
      ReplyContent(text: ReplyText.parse('hi')!),
    );
    final endpoint = RepliesUnderWebAddress(
      AddressPrefix.of(_site, PathPrefix.parse('/reply/')!),
    );
    RulesVersion version() => _rulesVersion(
      rules: [
        _webRequestsRow(
          'own-endpoint',
          GrantToMakeWebRequests(
            ToOwnReplyEndpoint.of([_site])!,
            GoesAsSignIn(_signIn),
          ),
        ),
      ],
    );

    test("grants the reply as the row's sign-in, under that row", () {
      final grants = _grants(version: version(), replyEndpoint: endpoint);
      expect(
        grants.onReply(_trajectory, reply),
        isA<GrantReply>()
            .having((g) => g.signIn, 'signIn', _signIn)
            .having((g) => g.by, 'by', _byRow('own-endpoint')),
      );
    });

    test('refuses when the trajectory has no reply endpoint', () {
      final grants = _grants(version: version());
      expect(
        grants.onReply(_trajectory, reply),
        isA<Refuse>().having(
          (r) => r.reason.why,
          'why',
          'no reply endpoint for this trajectory',
        ),
      );
    });

    test("refuses when no row grants the endpoint's origin", () {
      final grants = _grants(version: _rulesVersion(), replyEndpoint: endpoint);
      expect(
        grants.onReply(_trajectory, reply),
        isA<Refuse>().having(
          (r) => r.reason.why,
          'why',
          'no sign-in to reply as',
        ),
      );
    });
  });

  group('GrantsReaches.onFetch', () {
    test('grants a fetch under the row that covers its path', () {
      final grants = _grants(
        version: _rulesVersion(
          rules: [
            _fetchRow(
              'docs',
              GrantToFetch(
                FromAddressesUnder(
                  AddressPrefix.of(_site, PathPrefix.parse('/docs/')!),
                ),
                GoesAsSignIn(_signIn),
              ),
            ),
          ],
        ),
      );
      expect(
        grants.onFetch(_trajectory, _fetch(_site, '/docs/page')),
        _fetchGranted('docs', _staysUnder(_site, '/docs/')),
      );
    });

    test('refuses a fetch under no matching row', () {
      final grants = _grants(version: _rulesVersion());
      expect(
        grants.onFetch(_trajectory, _fetch(_otherSite, '/')),
        _refusedNoRowCovers,
      );
    });

    test('a FromPathsMatching row grants a path its pattern matches and '
        'refuses one it does not', () {
      final pattern = PathPattern.parse(
        '/v1.0/drives/D/items/F:/{name}:/content',
      )!;
      final grants = _grants(
        version: _rulesVersion(
          rules: [
            _fetchRow(
              'drive-file',
              GrantToFetch(
                FromPathsMatching.of(_site, [pattern])!,
                GoesAsSignIn(_signIn),
              ),
            ),
          ],
        ),
      );

      expect(
        grants.onFetch(
          _trajectory,
          _fetch(_site, '/v1.0/drives/D/items/F:/a.docx:/content'),
        ),
        // A pattern bounds exactly the paths it spells, so it follows none.
        _fetchGranted('drive-file', const FollowsNoRedirect()),
      );
      expect(
        grants.onFetch(
          _trajectory,
          _fetch(_site, '/v1.0/drives/D/items/OTHER/content'),
        ),
        _refusedNoRowCovers,
      );
    });
  });

  group('GrantsReaches: files, programs and model calls', () {
    test('Reads and Writes are refused by the rules, saying there is no file '
        'driver: agent_loop reads this reason off the logbook', () {
      final grants = _grants();
      final noFileDriver = isA<Refuse>()
          .having((r) => r.reason.why, 'why', 'no file driver on this machine')
          .having((r) => r.reason.by, 'by', DecidedBy.rules);

      expect(
        grants.onRead(_trajectory, const Reads(RelativePath.root)),
        noFileDriver,
      );
      expect(
        grants.onWrite(_trajectory, Writes(FileText(RelativePath.root, ''))),
        noFileDriver,
      );
    });

    test('Starts is granted by the makeup for a program it lists in '
        'programsItMayRun, naming the admission', () {
      final grants = _grants(
        makeup: _makeup(
          programsItMayRun: [ProgramName.parse('teams-reply-drawing')!],
        ),
      );
      expect(
        grants.onStart(
          _trajectory,
          Starts(ProgramName.parse('teams-reply-drawing')!, const Args([])),
        ),
        isA<GrantStart>().having(
          (g) => g.by,
          'by',
          AllowedByMakeup(admission: _admission),
        ),
      );
    });

    test('Starts is refused, naming the program, for one not in '
        'programsItMayRun', () {
      final grants = _grants(
        makeup: _makeup(
          programsItMayRun: [ProgramName.parse('teams-reply-drawing')!],
        ),
      );
      expect(
        grants.onStart(
          _trajectory,
          Starts(ProgramName.parse('dart')!, const Args([])),
        ),
        isA<Refuse>().having((r) => r.reason.why, 'why', contains('dart')),
      );
    });

    test("CallsTheModel goes out as the rules' starting model when no choice "
        'has been allowed', () {
      final grants = _grants(
        version: _rulesVersion(
          startingModel: ModelAndSignIn(
            signIn: ModelSignInName.parse('cam-teams')!,
            model: ModelName.parse('claude-opus-5-5')!,
          ),
        ),
      );
      expect(
        grants.onModelCall(
          _trajectory,
          CallsTheModel(
            ModelRequestEntryId(request: fakeEntryId(Uint8List.fromList([1]))),
          ),
        ),
        isA<GrantModelCall>().having(
          (g) => g.settings,
          'settings',
          isA<CallGoesAsStartingModel>()
              .having((s) => s.settings.signIn.name, 'signIn', 'cam-teams')
              .having(
                (s) => s.settings.model.value,
                'model',
                'claude-opus-5-5',
              ),
        ),
      );
    });
  });
}
