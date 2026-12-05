import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show ReplyEndpoint;
import 'package:is_flight_rules/is_flight_rules.dart';
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart' show SignIn;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart'
    show Origin, PathPrefix, WebPath;
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart'
    show ProposedRequest;

/// The [AirlockAllowedCallSettingsChoice] entry a trajectory's newest
/// allowed choice was written as, and the entry itself: what
/// [RulesVersion.callSettingsGrantFor] carries through untouched as its
/// own opaque `D`, and [_callSettingsGranted] reads back once the grant
/// names a row that still covers it.
typedef CallChoiceDecision = ({
  EntryId entry,
  AirlockAllowedCallSettingsChoice allowed,
});

/// Every production grant the airlock service makes, under this
/// trajectory's own [TrajectoryMakeup] (fixed at admission) and the live
/// [RulesVersion] [noteRulesVersion] keeps current (the newest
/// `rules-version` entry the service has read): [Reads] and [Writes] are
/// denied outright — there is no file driver to carry them out yet, and
/// the per-suit-OS-user design that will decide their containment hasn't
/// landed. A program is different — a suit on `sharesThisMachinesNetwork`
/// reaches the internet, so which programs may start is the trajectory's
/// own makeup, checked against [TrajectoryMakeup.allowsProgram].
///
/// Held in lib/, not bin/airlock_service.dart, so a test can reach it
/// directly rather than only through the whole service.
///
/// [noteTrajectoryStart] is called once per trajectory, when its own
/// admitted entry is read (`runAirlockService`'s own `onTrajectoryStarted`):
/// [decide] is given only a trajectory id, reach and makeup by
/// [DecidesActionsAndWritesToTheLogbook]'s own interface, so the
/// conversation address and replyEndpoint a grant needs are kept here, by
/// trajectory, rather than threaded through a signature this package does
/// not own.
final class GrantsReaches {
  final _atOf = <TrajectoryId, TrajectoryAddress?>{};
  final _replyEndpointOf = <TrajectoryId, ReplyEndpoint?>{};
  final _newestAllowedChoiceOf = <TrajectoryId, CallChoiceDecision>{};
  RulesVersion? _rulesVersion;

  /// [trajectory]'s own conversation address and replyEndpoint, read from
  /// the admitted entry that started it.
  void noteTrajectoryStart(
    TrajectoryId trajectory, {
    required TrajectoryAddress? at,
    required ReplyEndpoint? replyEndpoint,
  }) {
    _atOf[trajectory] = at;
    _replyEndpointOf[trajectory] = replyEndpoint;
  }

  /// The newest `rules-version` entry the service has read, which every
  /// decision beyond [Reads]/[Writes]/[Starts] is made under from now on.
  void noteRulesVersion(RulesVersion version) {
    _rulesVersion = version;
  }

  /// [trajectory]'s newest allowed call-settings choice, [decision] —
  /// whichever of the airlock's own [AirlockAllowedCallSettingsChoice]
  /// entries for it was judged most recently, live or rebuilt from the
  /// backlog. Every later model call checks [decision]'s row still covers
  /// it against the live rules version, so a row narrowed since can still
  /// withdraw it.
  void noteAllowedCallSettingsChoice(
    TrajectoryId trajectory,
    CallChoiceDecision decision,
  ) {
    _newestAllowedChoiceOf[trajectory] = decision;
  }

  Decision decide(
    TrajectoryId trajectory,
    Reach reach,
    TrajectoryMakeup makeup,
  ) {
    final at = _atOf[trajectory];
    return switch (reach) {
      Reads() ||
      Writes() => const Deny(RefusedByRules('no file driver on this machine')),
      Starts(:final program) => makeup.allowsProgram(program)
          ? const Allow.withNoPaths(by: null)
          : Deny(RefusedByRules('not granted: starts $program')),
      MakesWebRequests(:final requests) => switch (_rulesVersion) {
        null => const Deny(NoRulesEntry()),
        final rulesVersion => _grantEachWebRequest(
          rulesVersion,
          requests,
          replyEndpoint: _replyEndpointOf[trajectory],
          at: at,
        ),
      },
      FetchesFromWeb(:final origin, :final path, :final signIn) =>
        switch (_rulesVersion) {
          null => const Deny(NoRulesEntry()),
          final rulesVersion =>
            _grantFetch(rulesVersion, origin, path, signIn, at: at),
        },
      RepliesToOwnConversation() => switch (_rulesVersion) {
        null => const Deny(NoRulesEntry()),
        final rulesVersion =>
          _grantReply(rulesVersion, _replyEndpointOf[trajectory], at: at),
      },
      CallsTheModel() => switch (_rulesVersion) {
        null => const Deny(NoRulesEntry()),
        final rulesVersion => Allow.toCallTheModel(
          _callSettingsGranted(
            rulesVersion,
            at,
            _newestAllowedChoiceOf[trajectory],
          ),
        ),
      },
    };
  }
}

/// Every one of [requests] granted together, in order: a [MakesWebRequests]
/// sends them all or none, so the first missing grant denies the whole
/// reach, and the surviving grant collects one path prefix per request for
/// [Allow.grantedPathPrefixes] — never a web request unbounded.
///
/// [replyEndpoint] is the trajectory's own, or null when it has none: it is
/// what makes a [ToOwnReplyEndpoint] grant on some of [requests] matchable
/// at all.
Decision _grantEachWebRequest(
  RulesVersion rulesVersion,
  List<ProposedRequest> requests, {
  required ReplyEndpoint? replyEndpoint,
  required TrajectoryAddress? at,
}) {
  final prefixes = <PathPrefix>[];
  RuleName? firstRow;
  for (final request in requests) {
    switch (rulesVersion.webRequestsGrantFor(
      request.origin,
      request.path,
      request.signIn,
      leasedNow: const {},
      pooled: const {},
      replyEndpoint: replyEndpoint,
      at: at,
    )) {
      case null:
        return Deny(NoRowCovers(rules: rulesVersion.entry));
      case (row: final row, version: _, grant: _, grantedPathPrefix: final prefix):
        firstRow ??= row;
        prefixes.add(prefix);
    }
  }
  return Allow(
    by: AllowedByRow(firstRow!, rules: rulesVersion.entry),
    reliedOn: [rulesVersion.entry],
    grantedPathPrefixes: prefixes,
  );
}

/// Whether [rulesVersion] lets a reply go to [replyEndpoint], the
/// trajectory's own: denied outright with no endpoint, since there is
/// nowhere granted to post to; otherwise [Allow.toReplyTo] the confined
/// destination [RulesVersion.replyGrantFor] answers, never an endpoint this
/// package builds itself.
Decision _grantReply(
  RulesVersion rulesVersion,
  ReplyEndpoint? replyEndpoint, {
  required TrajectoryAddress? at,
}) {
  if (replyEndpoint == null) {
    return const Deny(
      RefusedByRules('no reply endpoint for this trajectory'),
    );
  }
  final grant = rulesVersion.replyGrantFor(
    replyEndpoint: replyEndpoint,
    leasedNow: const {},
    pooled: const {},
    at: at,
  );
  if (grant == null) {
    return const Deny(RefusedByRules('no sign-in to reply as'));
  }
  return Allow.toReplyTo(
    grant.to,
    asSignIn: grant.signIn,
    by: AllowedByRow(grant.row, rules: grant.version),
    reliedOn: [grant.version],
  );
}

/// Whether [rulesVersion] grants a fetch to [path] on [origin] as [signIn].
/// Nothing is relied on beyond the rules yet: `leasedNow` and `pooled` are
/// both empty until loop_launcher's lease-tracking entries exist (task 49).
Decision _grantFetch(
  RulesVersion rulesVersion,
  Origin origin,
  WebPath path,
  SignIn? signIn, {
  required TrajectoryAddress? at,
}) => switch (rulesVersion.fetchGrantFor(
  origin,
  path,
  signIn,
  leasedNow: const {},
  pooled: const {},
  at: at,
)) {
  null => Deny(NoRowCovers(rules: rulesVersion.entry)),
  (row: final row, version: _, grant: _, grantedPathPrefix: final prefix) =>
    Allow(
      by: AllowedByRow(row, rules: rulesVersion.entry),
      reliedOn: [rulesVersion.entry],
      grantedPathPrefixes: [prefix],
    ),
};

/// What an allowed [CallsTheModel] goes out as: [choice]'s own settings when
/// a row still covers them, or [rulesVersion]'s starting model when there is
/// none or it was withdrawn — [RulesVersion.callSettingsGrantFor]'s own
/// answer either way.
CallSettingsGranted _callSettingsGranted(
  RulesVersion rulesVersion,
  TrajectoryAddress? at,
  CallChoiceDecision? choice,
) {
  final granted = rulesVersion.callSettingsGrantFor<CallChoiceDecision>(
    newestAllowedChoice: switch (choice) {
      null => null,
      (entry: final entry, allowed: final allowed) => (
        decision: (entry: entry, allowed: allowed),
        row: allowed.row,
        chooser: allowed.chooser,
        settings: allowed.settings,
        effortChosen: allowed.effortChosen,
      ),
    },
    at: at,
  );
  return switch (granted) {
    FromStartingModel(:final version, :final startingModel) =>
      CallGoesAsStartingModel(startingModel, rules: version),
    ChosenUnderRow(
      decision: (entry: final entry, allowed: final allowed),
      version: final version,
    ) =>
      CallGoesAsChoice.of(allowed, decision: entry, rules: version),
    WithdrawnToStartingModel(
      decision: (entry: final entry, allowed: _),
      version: final version,
      startingModel: final startingModel,
    ) =>
      CallGoesAsStartingModelAfterWithdrawal(
        startingModel,
        withdrawn: entry,
        rules: version,
      ),
  };
}
