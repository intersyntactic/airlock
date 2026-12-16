import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show ReplyEndpoint;
import 'package:is_flight_rules/is_flight_rules.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart'
    show ModelSignInName;
import 'package:is_shapes/is_shapes.dart' show EntryId, TrajectoryId;
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart' show SignIn;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart'
    show Origin, WebPath;
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart'
    show KeepsWholeBody, ProposedRequest, RedirectRule, ResponseBodyRule;

/// The [AirlockAllowedCallSettingsChoice] entry a trajectory's newest
/// allowed choice was written as, and the entry itself: what
/// [RulesVersion.callSettingsGrantFor] carries through untouched as its
/// own opaque `D`, and [_callSettingsGranted] reads back once the grant
/// names a row that still covers it.
typedef CallChoiceDecision = ({
  EntryId entry,
  AirlockAllowedCallSettingsChoice allowed,
});

/// Every production ruling the airlock service gives [ProposalToDecide.decided],
/// one method per [Reach] kind, under this trajectory's own [TrajectoryMakeup]
/// (fixed at admission) and the live [RulesVersion] [noteRulesVersion] keeps
/// current (the newest `rules-version` entry the service has read): [Reads]
/// and [Writes] are refused outright — there is no file driver to carry them
/// out yet, and the per-suit-OS-user design that will decide their
/// containment hasn't landed. A program is different — a suit on
/// `sharesThisMachinesNetwork` reaches the internet, so which programs may
/// start is the trajectory's own makeup, checked against
/// [TrajectoryMakeup.allowsProgram].
///
/// Held in lib/, not bin/flight_director_service.dart, so a test can reach it
/// directly rather than only through the whole service.
///
/// [noteTrajectoryStart] is called once per trajectory, when its own
/// admitted entry is read (`runAirlockService`'s own `onTrajectoryStarted`):
/// each `onX` method is given only this trajectory's reach by
/// [ProposalToDecide.decided]'s own callback signature, so the makeup,
/// admission entry, address and replyEndpoint a ruling needs are kept here,
/// by trajectory, and the call site binds the trajectory id into each
/// closure it hands `decided`.
final class GrantsReaches {
  /// [modelDriversBySignIn] is deployment data: which model driver, by its
  /// own process's OS user, a model call's sign-in goes out through —
  /// [modelDriverOf]'s whole answer, read by `bin/flight_director_service.dart`
  /// from `FLIGHT_DIRECTOR_MODEL_DRIVER_SOCKETS`.
  GrantsReaches({this._modelDriversBySignIn = const {}});

  final Map<ModelSignInName, ModelDriver> _modelDriversBySignIn;
  final _atOf = <TrajectoryId, TrajectoryAddress?>{};
  final _makeupOf = <TrajectoryId, TrajectoryMakeup>{};
  final _admissionOf = <TrajectoryId, EntryId>{};
  final _replyEndpointOf = <TrajectoryId, ReplyEndpoint?>{};
  final _newestAllowedChoiceOf = <TrajectoryId, CallChoiceDecision>{};
  RulesVersion? _rulesVersion;

  /// [trajectory]'s own makeup, the entry that admitted it, its reply
  /// endpoint, and its conversation address, read from the admitted entry
  /// that started it.
  void noteTrajectoryStart(
    TrajectoryId trajectory, {
    required TrajectoryAddress? at,
    required TrajectoryMakeup makeup,
    required EntryId admission,
    required ReplyEndpoint? replyEndpoint,
  }) {
    _atOf[trajectory] = at;
    _makeupOf[trajectory] = makeup;
    _admissionOf[trajectory] = admission;
    _replyEndpointOf[trajectory] = replyEndpoint;
  }

  /// The newest `rules-version` entry the service has read, which every
  /// decision beyond [Reads]/[Writes]/[Starts] is made under from now on;
  /// null when the newest could not be read, which refuses them all.
  void noteRulesVersion(RulesVersion? version) {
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

  /// The model driver [signIn]'s calls go out through; null when no driver
  /// is deployed for it, which [ProposalToDecide.decided] denies as
  /// [NoModelDriverForSignIn].
  ModelDriver? modelDriverOf(ModelSignInName signIn) =>
      _modelDriversBySignIn[signIn];

  ReadRuling onRead(TrajectoryId trajectory, Reads reach) =>
      const Refuse(RefusedByRules('no file driver on this machine'));

  WriteRuling onWrite(TrajectoryId trajectory, Writes reach) =>
      const Refuse(RefusedByRules('no file driver on this machine'));

  StartRuling onStart(TrajectoryId trajectory, Starts reach) {
    final makeup = _makeupOf[trajectory]!;
    if (!makeup.allowsProgram(reach.program)) {
      return Refuse(RefusedByRules('not granted: starts ${reach.program}'));
    }
    return GrantStart(
      by: AllowedByMakeup(admission: _admissionOf[trajectory]!),
    );
  }

  WebRequestsRuling onWebRequests(
    TrajectoryId trajectory,
    MakesWebRequests reach,
  ) => switch (_rulesVersion) {
    null => const Refuse(NoRulesEntry()),
    final rulesVersion => _grantEachWebRequest(
      rulesVersion,
      reach.requests,
      replyEndpoint: _replyEndpointOf[trajectory],
      at: _atOf[trajectory],
    ),
  };

  FetchRuling onFetch(TrajectoryId trajectory, FetchesFromWeb reach) =>
      switch (_rulesVersion) {
        null => const Refuse(NoRulesEntry()),
        final rulesVersion => _grantFetch(
          rulesVersion,
          reach.origin,
          reach.path,
          reach.signIn,
          at: _atOf[trajectory],
        ),
      };

  ModelCallRuling onModelCall(TrajectoryId trajectory, CallsTheModel reach) =>
      switch (_rulesVersion) {
        null => const Refuse(NoRulesEntry()),
        final rulesVersion => GrantModelCall(
          _callSettingsGranted(
            rulesVersion,
            _atOf[trajectory],
            _newestAllowedChoiceOf[trajectory],
          ),
        ),
      };

  ReplyRuling onReply(
    TrajectoryId trajectory,
    RepliesToOwnConversation reach,
  ) => switch (_rulesVersion) {
    null => const Refuse(NoRulesEntry()),
    final rulesVersion => _grantReplySignIn(
      rulesVersion,
      _replyEndpointOf[trajectory],
      at: _atOf[trajectory],
    ),
  };
}

/// Every one of [requests] granted together, in order: a [MakesWebRequests]
/// sends them all or none, so the first missing grant refuses the whole
/// reach. [ruleFor] answers each request's own redirect rule and who
/// granted it, by identity, since two structurally equal requests in one
/// reach are still two separate grants.
///
/// [replyEndpoint] is the trajectory's own, or null when it has none: it is
/// what makes a [ToOwnReplyEndpoint] grant on some of [requests] matchable
/// at all.
WebRequestsRuling _grantEachWebRequest(
  RulesVersion rulesVersion,
  List<ProposedRequest> requests, {
  required ReplyEndpoint? replyEndpoint,
  required TrajectoryAddress? at,
}) {
  final ruledFor =
      Map<
        ProposedRequest,
        ({RedirectRule rule, ResponseBodyRule keeps, AllowedByRowOrPerson by})
      >.identity();
  for (final request in requests) {
    final grant = rulesVersion.webRequestsGrantFor(
      request.origin,
      request.path,
      request.signIn,
      leasedNow: const {},
      pooled: const {},
      replyEndpoint: replyEndpoint,
      at: at,
    );
    if (grant == null) {
      return Refuse(NoRowCovers(rules: rulesVersion.entry));
    }
    ruledFor[request] = (
      rule: grant.redirects,
      keeps: _keepsWhatTheRequestAsks,
      by: AllowedByRow(grant.row, rules: rulesVersion.entry),
    );
  }
  return GrantWebRequests(
    ruleFor: (request) => ruledFor[request]!,
    reliedOn: [rulesVersion.entry],
  );
}

/// Whether [rulesVersion] lets a reply go to [replyEndpoint], the
/// trajectory's own: refused outright with no endpoint, since there is
/// nowhere granted to post to; otherwise [GrantReply] with the sign-in and
/// row [RulesVersion.replyGrantFor] answers.
ReplyRuling _grantReplySignIn(
  RulesVersion rulesVersion,
  ReplyEndpoint? replyEndpoint, {
  required TrajectoryAddress? at,
}) {
  if (replyEndpoint == null) {
    return const Refuse(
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
    return const Refuse(RefusedByRules('no sign-in to reply as'));
  }
  return GrantReply(
    signIn: grant.signIn,
    by: AllowedByRow(grant.row, rules: grant.version),
  );
}

/// Whether [rulesVersion] grants a fetch to [path] on [origin] as [signIn].
/// Nothing is relied on beyond the rules yet: `leasedNow` and `pooled` are
/// both empty until the logbook holds entries that track leases.
FetchRuling _grantFetch(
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
  null => Refuse(NoRowCovers(rules: rulesVersion.entry)),
  (row: final row, version: _, redirects: final redirects, redirectRows: _) =>
    GrantFetch(
      rule: redirects,
      keeps: _keepsWhatTheRequestAsks,
      by: AllowedByRow(row, rules: rulesVersion.entry),
    ),
};

/// What every web grant keeps of a response body: all the request asks
/// for, since no rules row narrows a body yet.
const ResponseBodyRule _keepsWhatTheRequestAsks = KeepsWholeBody();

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
