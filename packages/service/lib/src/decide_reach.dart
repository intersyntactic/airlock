import 'package:is_action_vocabulary/is_action_vocabulary.dart'
    show
        AskTheModelAction,
        FetchAction,
        MakeWebRequestsAction,
        PostAction,
        RunAction,
        WriteAction;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show PostEndpoint;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show ModelDriver, UnitRun;
import 'package:is_flight_director_deciding/is_flight_director_deciding.dart';
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_flight_rules/is_flight_rules.dart';
import 'package:is_account_vocabulary/is_account_vocabulary.dart' show Account;
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show EntryId, TrajectoryId;
import 'package:is_program_request_vocabulary/is_program_request_vocabulary.dart'
    show ProgramsFolder;
import 'package:is_relative_path_vocabulary/is_relative_path_vocabulary.dart'
    show RelativePath;
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show Agency, ProgramDriverUser, Suit;
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart'
    show ProposedRequest, RedirectRule, ResponseBodyRule;

/// The [FlightDirectorAllowedCallSettingsChoice] a trajectory's newest
/// allowed choice was written as, and the entry itself: what
/// [RulesVersion.callSettingsGrantFor] carries through untouched as its
/// own opaque `D`, and [_callSettingsGranted] reads back once the grant
/// names a row that still covers it.
typedef CallChoiceDecision = ({
  EntryId entry,
  FlightDirectorAllowedCallSettingsChoice allowed,
});

/// Every production ruling the service gives [ProposalToDecide.decided],
/// one method per kind of action, under the trajectory's own
/// [TrajectoryMakeup] (fixed at admission) and the newest [RulesVersion]
/// the service has read.
///
/// Reads and writes are refused: no file driver serves a suit yet. Which
/// programs a run may start is the trajectory's makeup, and where they are
/// is the folder the suit's program driver says it serves from; a suit no
/// program driver serves yet runs nothing.
///
/// Each `onX` method takes the trajectory it decides for, which the call
/// site binds into each closure it hands `decided`.
final class GrantsReaches {
  /// [modelDriversByAccount] is deployment data: which model driver, by its
  /// own process's OS user, a model call's account goes out through,
  /// read by `bin/flight_director_service.dart` from
  /// `FLIGHT_DIRECTOR_MODEL_DRIVER_USERS`.
  ///
  /// [agency] is the flight director's own: only its program drivers say
  /// where a suit's programs are.
  GrantsReaches({
    required this._agency,
    this._modelDriversByAccount = const {},
  });

  final Agency _agency;
  final Map<Account, ModelDriver> _modelDriversByAccount;
  final _atOf = <TrajectoryId, TrajectoryAddress?>{};
  final _makeupOf = <TrajectoryId, TrajectoryMakeup>{};
  final _admissionOf = <TrajectoryId, EntryId>{};
  final _postEndpointOf = <TrajectoryId, PostEndpoint?>{};
  final _newestAllowedChoiceOf = <TrajectoryId, CallChoiceDecision>{};
  final _programsServedFor = <Suit, ({UnitRun run, ProgramsFolder folder})>{};
  RulesVersion? _rulesVersion;

  /// [trajectory]'s own makeup, the entry that admitted it, its post
  /// endpoint, and its conversation address, read from the admitted entry
  /// that started it.
  void noteTrajectoryStart(
    TrajectoryId trajectory, {
    required TrajectoryAddress? at,
    required TrajectoryMakeup makeup,
    required EntryId admission,
    required PostEndpoint? postEndpoint,
  }) {
    _atOf[trajectory] = at;
    _makeupOf[trajectory] = makeup;
    _admissionOf[trajectory] = admission;
    _postEndpointOf[trajectory] = postEndpoint;
  }

  void noteRulesVersion(RulesVersion? version) {
    _rulesVersion = version;
  }

  void noteAllowedCallSettingsChoice(
    TrajectoryId trajectory,
    CallChoiceDecision decision,
  ) {
    _newestAllowedChoiceOf[trajectory] = decision;
  }

  /// [user]'s program driver serves programs from [folder] in its process
  /// [run], as its newest serving entry says. Another agency's driver is
  /// ignored: deciding denies every proposal on its suits.
  void noteProgramDriverServing(
    ProgramDriverUser user,
    UnitRun run,
    ProgramsFolder folder,
  ) {
    if (user.agency != _agency) return;
    _programsServedFor[user.suit] = (run: run, folder: folder);
  }

  /// [user]'s program driver process [run] stopped. It ends only that run,
  /// so a stop arriving after a newer run's serving ends nothing.
  void noteProgramDriverStopped(ProgramDriverUser user, UnitRun run) {
    if (user.agency != _agency) return;
    if (_programsServedFor[user.suit]?.run == run) {
      _programsServedFor.remove(user.suit);
    }
  }

  ModelDriver? modelDriverOf(Account account) =>
      _modelDriversByAccount[account];

  ReadRuling onRead(TrajectoryId trajectory, RelativePath path) =>
      const Refuse(RefusedByRules('no file driver on this machine'));

  WriteRuling onWrite(TrajectoryId trajectory, WriteAction action) =>
      const Refuse(RefusedByRules('no file driver on this machine'));

  /// A run of a program [trajectory]'s makeup allows, from the folder
  /// [suit]'s program driver serves.
  RunRuling onRun(TrajectoryId trajectory, Suit suit, RunAction action) {
    final makeup = _makeupOf[trajectory]!;
    if (!makeup.allowsProgram(action.program)) {
      return Refuse(RefusedByRules('not granted: runs ${action.program}'));
    }
    final folder = _programsServedFor[suit]?.folder;
    if (folder == null) {
      return const Refuse(
        RefusedByRules('no program driver serves this suit yet'),
      );
    }
    return GrantRun(
      by: AllowedByMakeup(admission: _admissionOf[trajectory]!),
      programsIn: folder,
    );
  }

  WebRequestsRuling onWebRequests(
    TrajectoryId trajectory,
    MakeWebRequestsAction action,
  ) => switch (_rulesVersion) {
    null => const Refuse(NoRulesEntry()),
    final rulesVersion => _grantEachWebRequest(
      rulesVersion,
      action.requests.requests,
      postEndpoint: _postEndpointOf[trajectory],
      at: _atOf[trajectory],
    ),
  };

  FetchRuling onFetch(TrajectoryId trajectory, FetchAction action) =>
      switch (_rulesVersion) {
        null => const Refuse(NoRulesEntry()),
        final rulesVersion => _grantFetch(
          rulesVersion,
          action.fetch.asRequest,
          at: _atOf[trajectory],
        ),
      };

  /// A model call on [trajectory], read from [entries], the request and
  /// piece entries on that trajectory's own chain.
  ModelCallRuling onModelCall(
    TrajectoryId trajectory,
    AskTheModelAction action,
    EntriesReadFromTrajectory entries,
  ) => switch (_rulesVersion) {
    null => const Refuse(NoRulesEntry()),
    final rulesVersion => GrantModelCall(
      _callSettingsGranted(
        rulesVersion,
        _atOf[trajectory],
        _newestAllowedChoiceOf[trajectory],
      ),
      entries: entries,
    ),
  };

  PostRuling onPost(TrajectoryId trajectory, PostAction action) =>
      switch (_rulesVersion) {
        null => const Refuse(NoRulesEntry()),
        final rulesVersion => _grantPostAccount(
          rulesVersion,
          _postEndpointOf[trajectory],
          at: _atOf[trajectory],
        ),
      };
}

/// What [request] goes as: the account it names, or nobody. A proposal
/// can't name a pool's leased bot.
GoesAs _goesAs(ProposedRequest request) => switch (request.account) {
  final account? => GoesAsAccount(account),
  null => const GoesAsNobody(),
};

WebRequestsRuling _grantEachWebRequest(
  RulesVersion rulesVersion,
  List<ProposedRequest> requests, {
  required PostEndpoint? postEndpoint,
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
      _goesAs(request),
      pooled: const {},
      postEndpoint: postEndpoint,
      at: at,
    );
    if (grant == null) {
      return Refuse(NoRowCovers(rules: rulesVersion.entry));
    }
    ruledFor[request] = (
      rule: grant.redirects,
      keeps: grant.keeps,
      by: AllowedByRow(grant.row, rules: rulesVersion.entry),
    );
  }
  return GrantWebRequests(
    ruleFor: (request) => ruledFor[request]!,
    reliedOn: [rulesVersion.entry],
  );
}

/// The account a post to [postEndpoint] goes as. A row that posts as a
/// pool's leased bot is refused: nothing records leases yet, so no
/// trajectory holds one.
PostRuling _grantPostAccount(
  RulesVersion rulesVersion,
  PostEndpoint? postEndpoint, {
  required TrajectoryAddress? at,
}) {
  if (postEndpoint == null) {
    return const Refuse(RefusedByRules('no post endpoint for this trajectory'));
  }
  return switch (rulesVersion.postGrantFor(
    postEndpoint: postEndpoint,
    leasedNow: const {},
    pooled: const {},
    at: at,
  )) {
    null => const Refuse(RefusedByRules('no account to post as')),
    (goesAs: GoesAsBotLeasedFrom(), row: _, version: _, account: _, to: _) =>
      const Refuse(RefusedByRules('no bot lease to post as')),
    (:final account, :final row, :final version, goesAs: _, to: _) => GrantPost(
      account: account,
      by: AllowedByRow(row, rules: version),
    ),
  };
}

FetchRuling _grantFetch(
  RulesVersion rulesVersion,
  ProposedRequest fetch, {
  required TrajectoryAddress? at,
}) => switch (rulesVersion.fetchGrantFor(
  fetch.origin,
  fetch.path,
  _goesAs(fetch),
  pooled: const {},
  at: at,
)) {
  null => Refuse(NoRowCovers(rules: rulesVersion.entry)),
  (:final row, version: _, :final redirects, redirectRows: _, :final keeps) =>
    GrantFetch(
      rule: redirects,
      keeps: keeps,
      by: AllowedByRow(row, rules: rulesVersion.entry),
    ),
};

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
