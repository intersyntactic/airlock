import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:async/async.dart' show StreamGroup;
import 'package:checked_json/checked_json.dart'
    show JsonObject, VouchedJsonValue;
import 'package:is_action_vocabulary/is_action_vocabulary.dart'
    show
        AskTheModelAction,
        FetchAction,
        ModelRequestEntryId,
        MakeWebRequestsAction,
        PostAction,
        RunAction,
        WriteAction;
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart'
    show ActionProposedByAgentLoop, ModelRequestFromPieces, ModelRequestPiece;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show
        PostEndpoint,
        PostsThroughDriverToAddress,
        PostsUnderWebAddress,
        PostsWithPinnedBodyFields,
        WritesPostRequests;
import 'package:is_deck_chief_entries/is_deck_chief_entries.dart'
    show UsersAssignedToTrajectory;
import 'package:is_docking_station_entries/is_docking_station_entries.dart'
    show DockingStationEntryKind;
import 'package:is_docking_station_entries/trajectory_followers.dart'
    show
        CallSettingsChosen,
        CallSettingsChosenRead,
        DeliveryItem,
        EventGoesOnTrajectory,
        EventJoinsMission,
        EventNotAdmittedRead,
        MissionEndedRead,
        NotADecision,
        RulesVersionRead,
        TrajectoryClosedRead,
        TrajectoryStarts,
        UnreadableForTrajectoryFollowers,
        readForTrajectoryFollowers;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show
        DriverProcessServing,
        DriverProcessStopped,
        ModelDriver,
        ProgramDriver,
        UnitRun,
        OtherDriverProcessServing,
        ProgramDriverProcessServing;
import 'package:is_flight_director_deciding/is_flight_director_deciding.dart';
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_flight_rules/is_flight_rules.dart';
import 'package:is_logbook_client/is_logbook_client.dart'
    show CaughtUp, Entry, Subscribed;
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show
        AllowHead,
        DecisionBody,
        DecisionHead,
        DenyHead,
        Kind,
        SenderWritableKind;
import 'package:is_model_vocabulary/is_model_vocabulary.dart'
    show ModelSignInName;
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show EntryId, TrajectoryId;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_program_request_vocabulary/is_program_request_vocabulary.dart'
    show ProgramsFolder;
import 'package:is_relative_path_vocabulary/is_relative_path_vocabulary.dart'
    show RelativePath;
import 'package:is_tool_definition_vocabulary/is_tool_definition_vocabulary.dart'
    show ProposalCheck;
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show Agency, ProgramDriverUser, Suit;

import 'decide_reach.dart' show CallChoiceDecision;
import 'entry_index.dart';
import 'logbook_client.dart';
import 'trajectory.dart';

/// A [DecidesActionsAndWritesToTheLogbook] that sends what it decides and
/// the entries that follow to `is_logbook`'s one writer, over a
/// [LogbookClient].
///
/// Deciding itself is is_flight_director_deciding's [ProposalToDecide.decided],
/// called before a [Trajectory] is ever reached (see `runFlightDirectorService`'s
/// own `consider`): this type only ever writes what was already decided,
/// and how a decision no driver answered ended.
final class FlightDirectorEntryWriter
    implements DecidesActionsAndWritesToTheLogbook {
  /// [sleep] is what each write waits on between retries of a failed
  /// write, the real clock by default — passed in so a test can make it
  /// return at once instead of actually waiting out a backoff.
  ///
  /// [stopRequested] completes when the service is asked to stop. A write
  /// the logbook is not answering then stops retrying and throws
  /// [StoppedBeforeTheLogbookAnswered], which leaves it as a crash would.
  /// Pass the same signal [runFlightDirectorService] drains on. Null means
  /// nothing stops the retries.
  FlightDirectorEntryWriter(
    this._logbook, {
    this._sleep = _delay,
    Future<void>? stopRequested,
  }) : _stopRequested = stopRequested {
    stopRequested?.then((_) => _stopSeen = true);
  }

  final SendsToTheLogbook _logbook;
  final Future<void>? _stopRequested;
  var _stopSeen = false;
  final Future<void> Function(Duration duration) _sleep;

  /// Writes [decision] under [FlightDirectorDecisionOnAction.kind], as
  /// [FlightDirectorDecisionOnAction.toEntryBody] encodes it: `is_logbook`'s own
  /// design is that nothing checks a decision as it runs, so a person
  /// reads its one JSON line instead.
  ///
  /// A refusal about this one proposal or these bytes is returned, not
  /// thrown, so one proposal can't stop the service: a restart would
  /// decide it the same way and be refused again. A refusal that reaches
  /// every write like this one, such as a sender table that doesn't let
  /// this user write decisions, still throws.
  ///
  /// A [LogbookFailed] write retries the same bytes with backoff, since
  /// they are kept once: an allow carries its own `validUntil`, so a
  /// decision made again after a restart would be different bytes.
  @override
  Future<DecisionWrite> writeDecision(
    FlightDirectorDecisionOnAction decision,
  ) async {
    try {
      final entry = await _sendUntilKept(
        FlightDirectorDecisionOnAction.kind,
        decision.toEntryBody(),
      );
      return switch (decision.decision) {
        final Allow<Object> allow => AllowKept._(decision, entry, allow),
        final Deny deny => DenyKept._(decision, entry, deny),
      };
    } on LogbookRefused catch (e, stack) {
      return DecisionRefused(switch (e.reach) {
        RefusalReach.answeredElsewhere => DecisionNotKept.decidedElsewhere,
        RefusalReach.missionEnded => DecisionNotKept.missionEnded,
        RefusalReach.trajectoryClosed => DecisionNotKept.trajectoryClosed,
        RefusalReach.noTrajectory => DecisionNotKept.noTrajectory,
        RefusalReach.theseBytes => DecisionNotKept.bytesRefused,
        RefusalReach.tooEarly ||
        RefusalReach.everyWriteLikeIt => Error.throwWithStackTrace(e, stack),
      });
    }
  }

  /// Waits out the backoff before the [attempt]th retry of a failed write,
  /// or throws [StoppedBeforeTheLogbookAnswered] once a stop is requested,
  /// whichever comes first.
  Future<void> _waitToRetry(int attempt) async {
    final stop = _stopRequested;
    if (!_stopSeen) {
      await (stop == null
          ? _sleep(_backoff(attempt))
          : Future.any([_sleep(_backoff(attempt)), stop]));
    }
    if (_stopSeen) throw const StoppedBeforeTheLogbookAnswered();
  }

  /// Sends [body] once, retrying a [LogbookFailed] write with backoff
  /// until it is kept: the same bytes sent again are kept once. Throws any
  /// refusal.
  Future<ObjectId> _sendUntilKept(
    SenderWritableKind kind,
    Uint8List body,
  ) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await _logbook.send(kind, body);
      } on LogbookFailed {
        await _waitToRetry(attempt);
      }
    }
  }

  /// Writes [answer] for [decision] extending [previous], in place of an
  /// entry whose bytes the logbook refused. Returns false when another
  /// outcome answered first.
  Future<bool> _answerInstead(
    FlightDirectorDecisionOnAction decision,
    ObjectId previous,
    Outcome<Never> answer,
  ) {
    return _sendOutcome(
      Kind.outcomeOfProposedAction,
      utf8.encode(
        jsonEncode(
          outcomeOfProposedActionToJson(
            decision.proposed,
            answer.toJson((_) => null),
          ),
        ),
      ),
      previous: previous,
    );
  }

  /// Sends [body] extending [previous], retrying a [LogbookFailed] write
  /// with backoff, since the same bytes sent again are kept once. Returns
  /// false when another entry already extends [previous]: the proposal is
  /// answered there. Throws any refusal, which only [RefusalReach]'s
  /// answered-elsewhere and these-bytes cases leave to the caller.
  Future<bool> _sendOutcome(
    SenderWritableKind kind,
    Uint8List body, {
    required ObjectId previous,
  }) async {
    for (var attempt = 0; ; attempt++) {
      try {
        await _logbook.send(kind, body, previous: previous);
        return true;
      } on LogbookNotTip {
        return false;
      } on LogbookRefused catch (e) {
        if (e.reach == RefusalReach.answeredElsewhere) return false;
        rethrow;
      } on LogbookFailed {
        await _waitToRetry(attempt);
      }
    }
  }

  /// Writes [denied]'s [NothingRan] extending the entry it was kept as.
  ///
  /// The outcome is [outcomeOfProposedActionToJson], under
  /// [Kind.outcomeOfProposedAction]: the loop's `propose()` is waiting to
  /// decode exactly that back, and a human line there would leave it
  /// waiting forever instead of failing loudly.
  ///
  /// A [LogbookFailed] write (the logbook unreachable, or no telling
  /// whether it landed) retries with backoff until it answers, rather than
  /// crashing the whole service: retrying this exact write is safe even if
  /// the first attempt landed, since [LogbookClient.send] treats
  /// [AlreadyRecorded] as success. A reason too large or the wrong shape
  /// to keep is answered by a small outcome in its place, so the loop is
  /// still answered. Returns null when the deny's own outcome is not the
  /// one kept.
  @override
  Future<NothingRan?> answerDeny(DenyKept denied) async {
    final result = NothingRan(denied.deny.why);
    final body = jsonEncode(
      outcomeOfProposedActionToJson(
        denied.decision.proposed,
        result.toJson((_) => null),
      ),
    );
    try {
      final kept = await _sendOutcome(
        Kind.outcomeOfProposedAction,
        utf8.encode(body),
        previous: denied.entry,
      );
      return kept ? result : null;
    } on LogbookRefused catch (e) {
      if (e.reach != RefusalReach.theseBytes) rethrow;
      final why = 'the logbook could not keep its result: ${e.why}';
      await _answerInstead(denied.decision, denied.entry, NothingRan(why));
      return null;
    }
  }

  /// Answers [proposed] with [result], extending [extending]: a decision
  /// found with no outcome after it on a restart, a deny's [NothingRan] or
  /// an untaken allow's [allowExpired].
  ///
  /// The logbook's tip check makes this mutually exclusive with any other
  /// entry: if a take or an outcome landed first, [extending] is no longer
  /// the tip, and this returns false. A [LogbookFailed] write is retried
  /// with backoff until it answers, as in [answerDeny]. Any refusal
  /// throws, `not-yet` among them, which the caller writes again later.
  Future<bool> writeOutcomeExtending({
    required EntryId proposed,
    required ObjectId extending,
    required Outcome<Never> result,
  }) => _sendOutcome(
    Kind.outcomeOfProposedAction,
    utf8.encode(
      jsonEncode(
        outcomeOfProposedActionToJson(proposed, result.toJson((_) => null)),
      ),
    ),
    previous: extending,
  );

  /// Writes [refusal], the deny on an entry this package never decided,
  /// then the outcome extending it, so the loop waiting on that entry is
  /// answered rather than left waiting. The logbook refuses an outcome
  /// with no decision under it, so the deny goes first. A restart between
  /// the two writes the deny again, which comes back as the same entry.
  /// A deny or outcome that another one already holds the place of means
  /// the entry is answered there, and this writes nothing more.
  Future<void> writeRefusal(
    FlightDirectorRefusalOfUndecidedEntry refusal,
  ) async {
    // A deny lets nothing act, so it is retried however late it lands.
    final ObjectId denial;
    try {
      denial = await _sendUntilKept(
        FlightDirectorDecisionOnAction.kind,
        refusal.toEntryBody(),
      );
    } on LogbookRefused catch (e) {
      if (e.reach == RefusalReach.answeredElsewhere) return;
      rethrow;
    }
    await _sendOutcome(
      Kind.outcomeOfProposedAction,
      utf8.encode(jsonEncode(refusal.outcomeToJson())),
      previous: denial,
    );
  }

  /// Writes [line] under [skippedMalformedEntryKind], for a historical
  /// entry [runFlightDirectorService] skipped rather than crash-looping on: same
  /// "nothing checks it as it runs, a person reads it" pattern as
  /// [FlightDirectorDecisionOnAction]'s own kind.
  Future<void> writeLogbookEntry(String line) async {
    await _logbook.send(skippedMalformedEntryKind, utf8.encode(line));
  }

  /// Writes [allowed] as its own [FlightDirectorAllowedCallSettingsChoice.kind]
  /// entry: a fresh chain no trajectory owns, same as every other
  /// decision this package keeps. Returns the entry's own id, what
  /// [CallChoiceDecision.entry] names wherever this choice governs a
  /// later model call.
  Future<EntryId> writeAllowedCallSettingsChoice(
    FlightDirectorAllowedCallSettingsChoice allowed,
  ) async {
    final id = await _logbook.send(
      FlightDirectorAllowedCallSettingsChoice.kind,
      utf8.encode(jsonEncode(allowed.toJson())),
    );
    return EntryId.parse(id.hex)!;
  }

  /// Writes [refused] as its own [FlightDirectorRefusedCallSettingsChoice.kind]
  /// entry: a kind of its own, never a case of
  /// [FlightDirectorAllowedCallSettingsChoice], so reading the newest allowed
  /// choice can never pick up a refusal.
  Future<void> writeRefusedCallSettingsChoice(
    FlightDirectorRefusedCallSettingsChoice refused,
  ) async {
    await _logbook.send(
      FlightDirectorRefusedCallSettingsChoice.kind,
      utf8.encode(jsonEncode(refused.toJson())),
    );
  }
}

/// What [FlightDirectorEntryWriter.writeDecision] made of a decision: kept as an entry, or
/// refused for good.
sealed class DecisionWrite {
  const DecisionWrite();
}

/// A [decision] the logbook kept as [entry], which its answer extends.
/// Only [FlightDirectorEntryWriter.writeDecision] makes one, so the two always belong
/// together.
sealed class DecisionKept extends DecisionWrite {
  const DecisionKept._(this.decision, this.entry);

  final FlightDirectorDecisionOnAction decision;
  final ObjectId entry;
}

/// A kept [allow], left for its driver to take until it expires.
final class AllowKept extends DecisionKept {
  const AllowKept._(super.decision, super.entry, this.allow) : super._();

  final Allow<Object> allow;
}

/// A kept [deny], which [FlightDirectorEntryWriter.answerDeny] answers.
final class DenyKept extends DecisionKept {
  const DenyKept._(super.decision, super.entry, this.deny) : super._();

  final Deny deny;
}

/// A decision the logbook will never keep, for [reason].
final class DecisionRefused extends DecisionWrite {
  const DecisionRefused(this.reason);

  final DecisionNotKept reason;
}

/// Thrown by a [FlightDirectorEntryWriter] write that was waiting to retry when a stop was
/// requested. The write may or may not have landed. A restart reads the
/// logbook and answers whatever it left unanswered.
final class StoppedBeforeTheLogbookAnswered implements Exception {
  const StoppedBeforeTheLogbookAnswered();

  @override
  String toString() =>
      'StoppedBeforeTheLogbookAnswered: a stop was requested while a write '
      'was waiting to retry';
}

/// A historical entry [runFlightDirectorService] skipped instead of crashing on,
/// so systemd's restart-and-replay does not die on the same entry forever.
final skippedMalformedEntryKind = Kind.parse('skipped-malformed-entry')!;

/// [endpoint] paired with the one writer that can draw a post for its
/// kind, as deciding's [TrajectoryOnRecord] wants it; null when there is no
/// endpoint, or no writer claims the one there is. A post to an endpoint
/// this trajectory has no writer for runs nothing: deciding denies it the
/// same way as a post on a trajectory with no endpoint at all.
PostEndpointWithWriter? _postEndpointWithWriter(
  PostEndpoint? endpoint,
  WritesPostRequests<PostsUnderWebAddress>? webAddressPosts,
  PinnedBodyPostWriters? pinnedBodyPosts,
) => switch (endpoint) {
  null => null,
  final PostsUnderWebAddress to => switch (webAddressPosts) {
    null => null,
    final writer => UnderWebAddressWithWriter(to, writer),
  },
  final PostsWithPinnedBodyFields to => switch (pinnedBodyPosts?.writerFor(
    to,
  )) {
    null => null,
    final writer => PinnedBodyWithWriter(to, writer),
  },
  // No driver sends a post yet; still paired with its endpoint so a post
  // to it is denied as NoDriverForPostEndpoint, not as no endpoint at all.
  final PostsThroughDriverToAddress to => ThroughDriverEndpoint(to),
};

Future<void> _delay(Duration duration) => Future<void>.delayed(duration);

DateTime _readTheSystemClock() => DateTime.now();

/// How long a decision or outcome write waits before its (0-indexed)
/// [attempt]th retry:
/// 200ms, doubling each time, capped at 30s so a long-down logbook is
/// still checked regularly rather than ever less often. [attempt] is
/// clamped before shifting, so a long outage can't shift it into
/// overflow.
Duration _backoff(int attempt) =>
    Duration(milliseconds: 200 << attempt.clamp(0, 7));

/// A decision the backlog shows with nothing extending it yet.
sealed class _OpenDecision {
  const _OpenDecision(this.decision);

  /// The decision entry an answer extends.
  final ObjectId decision;
}

/// A deny not yet answered: its [NothingRan] is written at once.
final class _OpenDeny extends _OpenDecision {
  const _OpenDeny(super.decision, this.why);

  final String why;
}

/// An allow no driver has taken: expired once [validUntil] has passed. A
/// null [validUntil] is an allow whose body can't be read; its expiry is
/// written at once and again on every `not-yet` until the logbook keeps it.
final class _OpenAllow extends _OpenDecision {
  const _OpenAllow(super.decision, this.validUntil);

  final DateTime? validUntil;
}

/// The decision [decision], whose head is [head] and whose bytes are
/// [body], as an open decision.
_OpenDecision _openDecision(
  ObjectId decision,
  DecisionHead head,
  Uint8List body,
) => switch (head) {
  AllowHead() => _OpenAllow(decision, _validUntilOf(body)),
  DenyHead() => _OpenDeny(decision, _whyDenied(body)),
};

/// The `validUntil` of the allow [body] holds; null when it can't be read.
DateTime? _validUntilOf(Uint8List body) {
  try {
    return switch (FlightDirectorDecisionEntry.readFromHistory(body)) {
      FlightDirectorDecisionOnAction(decision: final Allow<Object> allow) =>
        allow.validUntil,
      FlightDirectorDecisionOnAction() ||
      FlightDirectorRefusalOfUndecidedEntry() => null,
    };
  } on FormatException {
    return null;
  }
}

/// The words a deny entry gives for itself, whichever of the two deny
/// shapes [body] holds.
String _whyDenied(Uint8List body) {
  try {
    switch (FlightDirectorDecisionEntry.readFromHistory(body)) {
      case FlightDirectorRefusalOfUndecidedEntry(:final why):
        return why.why;
      case FlightDirectorDecisionOnAction(decision: Deny(:final why)):
        return why;
      case FlightDirectorDecisionOnAction():
        break;
    }
  } on FormatException {
    // Unreadable past its head; the head alone says it was denied.
  }
  return 'the flight director denied it';
}

/// A trajectory's makeup, its given tools unchecked: the flight director
/// decides each proposal a tool makes when it arrives, by the rules. The
/// makeup is vouched for as not the model's text: it comes from an
/// admission, which the logbook takes only from the docking station.
TrajectoryMakeup _readMakeup(JsonObject json) => TrajectoryMakeup.fromJson(
  VouchedJsonValue.notWrittenBySender(json),
  check: ProposalCheck.none,
);

/// Of [entries], a trajectory's model-request and piece entries by id, the
/// ones [call] names: its request entry, then each piece the request
/// names that is among them. Deciding checks these, so one missing or
/// unreadable is denied there; this only spares it every other entry.
List<Uint8List> _entriesTheCallNames(
  Map<EntryId, Uint8List> entries,
  ModelRequestEntryId call,
) {
  final request = entries[call.request];
  if (request == null) return const [];
  final ModelRequestFromPieces named;
  try {
    final first = request.indexOf(0x0a);
    final second = first < 0 ? -1 : request.indexOf(0x0a, first + 1);
    if (second < 0) return [request];
    named = ModelRequestFromPieces.fromJson(
      JsonObject.decode(
        utf8.decode(Uint8List.sublistView(request, second + 1)),
      ),
    );
  } on FormatException {
    return [request];
  }
  return [
    request,
    for (final piece in {...named.systemPrompt.pieces, ...named.request.pieces})
      ?entries[piece],
  ];
}

final _admittedKind = DockingStationEntryKind.eventAdmittedToMission;
final _rulesVersionKind = DockingStationEntryKind.rulesVersion;
final _assignedKind = UsersAssignedToTrajectory.kind;
final _proposedKind = ActionProposedByAgentLoop.kind;
final _resultKind = Kind.outcomeOfProposedAction;
final _decisionKind = FlightDirectorDecisionOnAction.kind;
final _takeKind = Kind.take;
final _trajectoryClosedKind = Kind.trajectoryClosed;
final _callSettingsChosenKind = DockingStationEntryKind.callSettingsChosen;
final _allowedCallSettingsChoiceKind =
    FlightDirectorAllowedCallSettingsChoice.kind;
final _refusedCallSettingsChoiceKind =
    FlightDirectorRefusedCallSettingsChoice.kind;
final _servingKind = Kind.driverProcessServing;
final _stoppedKind = Kind.driverProcessStopped;
final _modelRequestKind = ModelRequestFromPieces.kind;
final _modelRequestPieceKind = ModelRequestPiece.kind;

/// Every kind the flight director reads from the logbook. Pass to
/// [LogbookReader.subscribe]'s `kinds` so the flight director asks for exactly
/// what it uses, instead of `*`: once the logbook's read socket grants by
/// kind, a reader that still asked for everything would be refused outright
/// rather than just denied the kinds it has no grant for.
final kindsTheFlightDirectorReads = {
  _admittedKind,
  _rulesVersionKind,
  _assignedKind,
  _proposedKind,
  _resultKind,
  _decisionKind,
  _takeKind,
  _trajectoryClosedKind,
  _callSettingsChosenKind,
  _allowedCallSettingsChoiceKind,
  _refusedCallSettingsChoiceKind,
  _servingKind,
  _stoppedKind,
  _modelRequestKind,
  _modelRequestPieceKind,
};

/// Merged into [runFlightDirectorService]'s subscription to mean "stop here":
/// its own type, never mistaken for a real [Subscribed] item.
final class _Drain {
  const _Drain();
}

/// An untaken allow on [proposed] whose expiry is due: answered
/// [allowExpired] extending [decision], the allow's own entry, on its
/// [attempt]th try.
final class _ExpiryDue {
  const _ExpiryDue(this.proposed, this.decision, {required this.attempt});

  final EntryId proposed;
  final ObjectId decision;
  final int attempt;

  /// The same expiry, tried once more.
  _ExpiryDue get again => _ExpiryDue(proposed, decision, attempt: attempt + 1);
}

/// How long from [now] until a moment strictly after [validUntil], which is
/// the first moment the logbook keeps an untaken allow's expiry: it refuses
/// one at `validUntil` itself as `not-yet`, and still accepts a take then.
Duration _untilPast(DateTime validUntil, DateTime now) {
  final wait = validUntil.difference(now) + const Duration(milliseconds: 1);
  return wait.isNegative ? Duration.zero : wait;
}

/// [a] and [b], interleaved as each fires — but, unlike [StreamGroup.merge],
/// ending as soon as either one does, the same as a bare `await for` over
/// [a] alone would. [runFlightDirectorService] relies on this: [a] (the logbook
/// subscription) ending cleanly must end the merged stream too, so the
/// process exits and systemd restarts it, rather than being left open and
/// reading nothing forever.
Stream<T> _mergeUntilFirstEnds<T>(Stream<T> a, Stream<T> b) {
  final out = StreamController<T>();
  late final StreamSubscription<T> subA;
  late final StreamSubscription<T> subB;
  void stop() {
    subA.cancel();
    subB.cancel();
    unawaited(out.close());
  }

  subA = a.listen(out.add, onError: out.addError, onDone: stop);
  subB = b.listen(out.add, onError: out.addError, onDone: stop);
  out.onCancel = () {
    subA.cancel();
    subB.cancel();
  };
  return out.stream;
}

/// [ProcessSignal.sigterm.watch] itself, watched lazily on [listen] rather
/// than eagerly here, so [runFlightDirectorService]'s default for [drainOn] can
/// be this type's own compile-time constant instead of a stream only
/// built when something actually subscribes to it.
final class _WatchesProcessSigterm extends Stream<void> {
  const _WatchesProcessSigterm();

  @override
  StreamSubscription<void> listen(
    void Function(void event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => ProcessSignal.sigterm
      .watch()
      .map((_) {})
      .listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );
}

/// Under is_logbook 0.2.0, [Entry.id] (chain-walking's own space, via
/// [Entry.previous]) is the [ObjectId] of the entry's bytes — the same
/// sha256 that gives an [EntryId] its hex — so chain identity and content
/// identity are now one id space (see lib/src/entry_index.dart). A
/// proposal's wire identity ([Trajectory.consider]'s `proposed`, and the
/// `proposed` field [readOutcomeOfProposedAction] reads back) is
/// [EntryId.parse] of that same [Entry.id]'s hex, since [EntryId] is
/// is_node_vocabulary's type, not is_logbook's — equal in value, never in
/// type.

/// [body] read as a [FlightDirectorAllowedCallSettingsChoice]; null when it is
/// not valid UTF-8, not JSON, or not that shape.
FlightDirectorAllowedCallSettingsChoice? _decodeAllowedCallSettingsChoice(
  Uint8List body,
) {
  try {
    return FlightDirectorAllowedCallSettingsChoice.fromJson(
      JsonObject.decode(utf8.decode(body)),
    );
  } on FormatException {
    return null;
  }
}

/// [body] read as a [FlightDirectorRefusedCallSettingsChoice]; null when it is
/// not valid UTF-8, not JSON, or not that shape.
FlightDirectorRefusedCallSettingsChoice? _decodeRefusedCallSettingsChoice(
  Uint8List body,
) {
  try {
    return FlightDirectorRefusedCallSettingsChoice.fromJson(
      JsonObject.decode(utf8.decode(body)),
    );
  } on FormatException {
    return null;
  }
}

/// One `proposed` entry, held from the backlog until it is known whether
/// [runFlightDirectorService] already answered it in an earlier run.
final class _Buffered {
  const _Buffered({
    required this.id,
    required this.recorded,
    required this.trajectory,
  });

  /// This entry's id, as [Trajectory.consider]'s `proposed` and
  /// [readOutcomeOfProposedAction]'s `proposed` name it — `is_shapes`'s
  /// [EntryId], not is_logbook's own [ObjectId]: the same sha256, a
  /// different type.
  final EntryId id;

  /// The entry's bytes as the logbook stored them, header included —
  /// [ProposalToDecide.read]'s own `storedRequest`, which names this
  /// entry's id itself ([ObjectId.of] these exact bytes), so nothing here
  /// passes [id] in alongside it to disagree.
  final Uint8List recorded;
  final TrajectoryId trajectory;
}

/// Runs the flight director until [subscribe]'s stream ends, which it never
/// should: the caller treats a return as the logbook going away.
///
/// A loop never reaches this service directly: the flight director has no
/// door of its own. It only follows the logbook as one of its subscribers,
/// and nothing subscribes to the flight director.
///
/// A trajectory is built once it has both its rules (from
/// `event-admitted-to-mission`) and its suit (from
/// `users-assigned-to-trajectory`); the two can arrive in either order. A
/// proposal considered before both have arrived is held, not refused (task
/// 55, Case A): [consider] puts it under its trajectory id until either the
/// trajectory builds (decided normally, just late) or its `trajectory-closed`
/// entry arrives (refused, since nothing will ever decide it now) — see
/// `awaitingTrajectory` below. An admitted entry that fails to parse at all
/// is the one case decided immediately: its trajectory can never get real
/// rules, so anything held for it is refused as soon as that's known, not
/// left to wait on a `trajectory-closed` entry that may be a long time
/// coming, or none at all.
///
/// A decision starts a chain of its own, attached to the proposal it
/// names, and the logbook keeps one decision per proposal (a second is
/// refused as `decided-again`). Before deciding anything new, this
/// rebuilds from the backlog which proposals are answered (an outcome on
/// their decision's chain), which a driver took, and which were decided
/// with nothing after the decision yet, which it answers rather than
/// decides again.
///
/// The flight director carries out nothing itself. A deny is answered at once. An
/// allow is left on the logbook for its driver to take; one no driver takes
/// is answered [allowExpired] once its `validUntil` has passed, which a
/// restart arms again from the decision it reads back. A due expiry is one
/// more item in this loop, beside the logbook's own entries, so it is
/// written in turn and stops the service the same way any write does. The
/// logbook refuses it as `not-yet` until its own clock passes
/// `validUntil`, and then it is written again after a backoff; a take
/// landing first leaves it to the driver.
///
/// Every write answers a [LogbookRefused] by its [RefusalReach]: a
/// proposal answered elsewhere is left to that answer; an allow that
/// can't attach is answered by a deny; bytes the logbook can't keep are
/// answered by a small entry in their place; and a refusal that would
/// refuse every write like it stops the service, since nothing could go
/// on and a running service would hide it.
///
/// Nothing is decided until the backlog has fully arrived ([CaughtUp]):
/// every `proposed` entry found before then is held in [_Buffered] rather
/// than acted on immediately, since a later `returned` entry in that same
/// backlog may show it was already answered in an earlier run of this
/// service. Once caught up, every still-unanswered buffered proposal is
/// considered, in the logbook's order, and every later one is considered as
/// it arrives.
///
/// [proposalsEnabled] is a hard gate on proposals: until the logbook
/// enforces that a trajectory's chain takes entries only from its own loop
/// user, any loop user could write a `proposed` entry onto any trajectory's
/// chain, and the flight director would act on it as that trajectory's own. While
/// it is false, every `proposed` entry is ignored outright — not buffered,
/// not considered, not counted as answered — and only `rules`/`suit`
/// bookkeeping from `admitted`/`assigned` still runs. Flip it only once
/// chain ownership is confirmed live (`FLIGHT_DIRECTOR_PROPOSALS_ENABLED`).
///
/// An allow is valid for [allowValidFor] from the time [now] gives when it
/// is decided. [startTimer] starts what an expiry waits on, until its
/// allow's `validUntil` and between `not-yet` retries.
///
/// Returns once [drainOn] fires and the entry in hand is finished, or once
/// the subscription ends, cancelling every expiry still waiting. Throws [StoppedBeforeTheLogbookAnswered] when the
/// entry in hand was waiting on a write the logbook wasn't answering and
/// the [FlightDirectorEntryWriter] given the same stop signal gave up on it.
Future<void> runFlightDirectorService({
  required Stream<Subscribed> Function() subscribe,
  required DecidesActionsAndWritesToTheLogbook writer,
  required bool proposalsEnabled,
  required EntryIndex entryIndex,
  required Future<void> Function(FlightDirectorRefusalOfUndecidedEntry refusal)
  writeRefusal,
  required Future<void> Function(String line) writeLogbookEntry,
  required Future<bool> Function({
    required EntryId proposed,
    required ObjectId extending,
    required Outcome<Never> result,
  })
  writeOutcomeExtending,
  required void Function(String line) say,
  void Function(
    TrajectoryId trajectory,
    TrajectoryAddress? at,
    TrajectoryMakeup makeup,
    EntryId admission,
    PostEndpoint? postEndpoint,
  )?
  onTrajectoryStarted,
  void Function(RulesVersion? version)? onRulesVersion,
  void Function(TrajectoryId trajectory, CallChoiceDecision decision)?
  onCallSettingsChosen,
  required Future<EntryId> Function(
    FlightDirectorAllowedCallSettingsChoice allowed,
  )
  writeAllowedCallSettingsChoice,
  required Future<void> Function(
    FlightDirectorRefusedCallSettingsChoice refused,
  )
  writeRefusedCallSettingsChoice,
  void Function(ProgramDriverUser user, UnitRun run, ProgramsFolder folder)?
  onProgramDriverServing,
  void Function(ProgramDriverUser user, UnitRun run)? onProgramDriverStopped,
  required Agency agency,
  required ModelDriver? Function(ModelSignInName signIn) modelDriverOf,
  required ReadRuling Function(TrajectoryId trajectory, RelativePath path)
  onRead,
  required WriteRuling Function(TrajectoryId trajectory, WriteAction action)
  onWrite,
  required RunRuling Function(
    TrajectoryId trajectory,
    Suit suit,
    RunAction action,
  )
  onRun,
  required WebRequestsRuling Function(
    TrajectoryId trajectory,
    MakeWebRequestsAction action,
  )
  onWebRequests,
  required FetchRuling Function(TrajectoryId trajectory, FetchAction action)
  onFetch,
  required ModelCallRuling Function(
    TrajectoryId trajectory,
    AskTheModelAction action,
    EntriesReadFromTrajectory entries,
  )
  onModelCall,
  required PostRuling Function(TrajectoryId trajectory, PostAction action)
  onPost,
  WritesPostRequests<PostsUnderWebAddress>? webAddressPosts,
  PinnedBodyPostWriters? pinnedBodyPosts,
  Stream<void> drainOn = const _WatchesProcessSigterm(),
  Duration allowValidFor = const Duration(minutes: 5),
  DateTime Function() now = _readTheSystemClock,
  Timer Function(Duration wait, void Function() then) startTimer = Timer.new,
}) async {
  final rulesOf = <TrajectoryId, TrajectoryMakeup>{};
  final suitOf = <TrajectoryId, Suit>{};
  final postEndpointOf = <TrajectoryId, PostEndpoint?>{};

  // Each open trajectory's model-request and model-request-piece entries,
  // by id, as the logbook stores them, read from that trajectory's own
  // chain: what a model call on it is checked against, so an entry another
  // trajectory holds is never sent with it. Dropped when it closes.
  final modelRequestEntriesOf = <TrajectoryId, Map<EntryId, Uint8List>>{};
  final trajectories = <TrajectoryId, Trajectory>{};
  final answered = <EntryId>{};
  final buffered = <_Buffered>[];
  var caughtUp = false;

  // The proposal each decision chain answers, by every entry on it this
  // service reads (the decision, and a driver's take of it), so an
  // outcome's proposal comes from the chain it extends, not from what its
  // body claims.
  final proposalOfChainEntry = <ObjectId, EntryId>{};

  // A decision with nothing after it yet, as the backlog left it: a deny
  // to answer, or an allow to expire if no driver takes it. The logbook
  // keeps one decision per proposal, so deciding it again would be
  // refused.
  final decidedUnanswered = <EntryId, _OpenDecision>{};

  // Proposals whose allow a driver took: the driver answers each, so the
  // flight director never expires one.
  final taken = <EntryId>{};

  // Expiries that have come due, merged into this loop beside the
  // logbook's own entries. Each waits on a timer in [waitingExpiries]; the
  // service cancels every one when its loop ends, since a timer left
  // running keeps the process alive until it fires.
  final dueExpiries = StreamController<_ExpiryDue>();
  final waitingExpiries = <Timer>{};
  void expireAfter(Duration wait, _ExpiryDue due) {
    late final Timer timer;
    timer = startTimer(wait, () {
      waitingExpiries.remove(timer);
      dueExpiries.add(due);
    });
    waitingExpiries.add(timer);
  }

  // [proposed]'s allow, kept as [decision], expired once [validUntil] has
  // passed, or at once when it is null.
  void expireUntaken(
    EntryId proposed,
    ObjectId decision,
    DateTime? validUntil,
  ) => expireAfter(
    validUntil == null ? Duration.zero : _untilPast(validUntil, now()),
    _ExpiryDue(proposed, decision, attempt: 0),
  );

  // Call-settings judging: the trajectory a relayed event's
  // own admission named it onto — the choice names only the event, never
  // the trajectory itself (is_docking_station_api's own design) — and
  // each trajectory's own conversation address, duplicated from what
  // [onTrajectoryStarted] already reports, since [GrantsReaches] keeps
  // its own copy privately and judging needs one here too.
  final admittedEventOf = <DeliveryItem, TrajectoryId>{};
  final atOf = <TrajectoryId, TrajectoryAddress?>{};

  // The newest `rules-version` this service has read, the same value
  // [onRulesVersion] hands to [GrantsReaches]: judging a choice needs it
  // directly, not only through that callback.
  RulesVersion? currentRulesVersion;

  // A `call-settings-chosen` entry already answered, by an allowed or a
  // refused choice already in the logbook: never judged twice. Rebuilt
  // from the backlog the same way [answered] is.
  final judgedChoices = <EntryId>{};

  // Choices read before the backlog is in. A choice comes before its own
  // judgment in logbook order, so judging it on sight would judge it
  // again on every restart, and differently if the rules had changed.
  final bufferedChoices =
      <({EntryId entry, CallSettingsChosen choice, TrajectoryId trajectory})>[];

  // Each choice's place in logbook order, and the place of the choice in
  // force for each trajectory: a choice judged late, after a newer one
  // was already allowed, must not displace it.
  final choiceOrder = <EntryId, int>{};
  final orderInForce = <TrajectoryId, int>{};
  void noteAllowedChoice(TrajectoryId trajectory, CallChoiceDecision decision) {
    final order = choiceOrder[decision.allowed.choice];
    final inForce = orderInForce[trajectory];
    if (order != null && inForce != null && order < inForce) return;
    if (order != null) orderInForce[trajectory] = order;
    onCallSettingsChosen?.call(trajectory, decision);
  }

  // Judges [choice] (named [entry] by its own logbook id, admitted onto
  // [trajectoryId]) against [currentRulesVersion]: allowed under a
  // [ChoiceAllowed] row, written as [FlightDirectorAllowedCallSettingsChoice]
  // and noted as the trajectory's newest allowed choice; refused
  // otherwise, written as [FlightDirectorRefusedCallSettingsChoice] and
  // changing nothing else. Adds [entry] to [judgedChoices] synchronously,
  // before either write: two live deliveries of the same entry, arriving
  // before its own echo comes back off the subscription, must not judge
  // it twice (its caller's own judgedChoices.contains check only catches
  // a delivery that arrives after this one has already finished).
  Future<void> judgeCallSettingsChoice(
    EntryId entry,
    CallSettingsChosen choice,
    TrajectoryId trajectoryId,
  ) async {
    judgedChoices.add(entry);
    final rulesVersion = currentRulesVersion;
    if (rulesVersion == null) {
      await writeRefusedCallSettingsChoice(
        FlightDirectorRefusedCallSettingsChoice(
          trajectoryId: trajectoryId,
          choice: entry,
          chooser: choice.chooser,
          reason: const NoRulesEntry(),
        ),
      );
      return;
    }
    switch (rulesVersion.choiceUnderRules(
      chooser: choice.chooser,
      at: atOf[trajectoryId],
      settings: choice.settings,
      effortChosen: choice.effort,
    )) {
      case ChoiceAllowed(
        row: final row,
        person: final person,
        version: final version,
      ):
        final allowed = FlightDirectorAllowedCallSettingsChoice(
          trajectoryId: trajectoryId,
          choice: entry,
          chooser: choice.chooser,
          person: person,
          row: row,
          rules: version,
          settings: choice.settings,
          effortChosen: choice.effort,
        );
        final decisionEntry = await writeAllowedCallSettingsChoice(allowed);
        noteAllowedChoice(trajectoryId, (
          entry: decisionEntry,
          allowed: allowed,
        ));
      case ChooserOnNoList(:final version):
        await writeRefusedCallSettingsChoice(
          FlightDirectorRefusedCallSettingsChoice(
            trajectoryId: trajectoryId,
            choice: entry,
            chooser: choice.chooser,
            reason: ChooserIsOnNoList(rules: version),
          ),
        );
      case NoRowCoversChoice(person: final person, version: final version):
        await writeRefusedCallSettingsChoice(
          FlightDirectorRefusedCallSettingsChoice(
            trajectoryId: trajectoryId,
            choice: entry,
            chooser: choice.chooser,
            reason: NoRowLetsPersonChoose(person, rules: version),
          ),
        );
    }
  }

  // [choice], named [entry], whose event is admitted onto [trajectoryId]:
  // held with the backlog until it is in, judged once otherwise.
  Future<void> takeChoice(
    EntryId entry,
    CallSettingsChosen choice,
    TrajectoryId trajectoryId,
  ) async {
    if (!caughtUp) {
      bufferedChoices.add((
        entry: entry,
        choice: choice,
        trajectory: trajectoryId,
      ));
    } else if (judgedChoices.contains(entry)) {
      say('${entry.hex}: already judged, skipping');
    } else {
      await judgeCallSettingsChoice(entry, choice, trajectoryId);
    }
  }

  // Choices whose event has no admission yet, by event. The choice names
  // only its event, and the admission can follow it in the log.
  final choicesAwaitingAdmission =
      <DeliveryItem, List<({EntryId entry, CallSettingsChosen choice})>>{};

  // [event] is admitted onto [trajectoryId]: every choice held for it is
  // taken now, in the order it arrived.
  Future<void> admit(DeliveryItem event, TrajectoryId trajectoryId) async {
    admittedEventOf[event] = trajectoryId;
    final held = choicesAwaitingAdmission.remove(event);
    if (held == null) return;
    for (final (:entry, :choice) in held) {
      await takeChoice(entry, choice, trajectoryId);
    }
  }

  // A proposal whose trajectory has no rules or suit *yet* is not the same
  // as one that never will. Held here instead of answered Refused outright,
  // it waits for whichever comes first: the trajectory's own
  // admitted/assigned entries (released below, once build() succeeds), or
  // its trajectory-closed entry (refused below, since nothing will ever
  // decide it now). No timeout: those entries can arrive minutes late, and
  // the loop waiting on an answer already just blocks, so a late answer
  // costs lateness, not silence.
  final awaitingTrajectory = <TrajectoryId, List<_Buffered>>{};

  // A trajectory [refuseAwaiting] has already answered for, by why: known
  // dead *before* some later proposal for it is ever considered (an
  // unreadable admission, or a trajectory-closed entry, can both arrive
  // ahead of the proposal they doom), so [consider] checks this first
  // rather than only draining whoever happened to be waiting already.
  final deadTrajectory = <TrajectoryId, TrajectoryNeverDecided>{};

  Trajectory? build(TrajectoryId id) {
    final existing = trajectories[id];
    if (existing != null) return existing;
    final makeup = rulesOf[id];
    final suit = suitOf[id];
    if (makeup == null || suit == null) return null;
    return trajectories[id] = Trajectory(id: id, writer: writer, suit: suit);
  }

  Future<void> consider(_Buffered entry) async {
    final dead = deadTrajectory[entry.trajectory];
    if (dead != null) {
      await writeRefusal(
        FlightDirectorRefusalOfUndecidedEntry.onTrajectoryNeverDecided(
          entry.recorded,
          dead,
        ),
      );
      return;
    }
    final trajectory = build(entry.trajectory);
    if (trajectory == null) {
      say(
        '${entry.id.hex}: proposed on ${entry.trajectory.hex}, which has '
        'no rules or suit yet — held until it does or the trajectory closes',
      );
      awaitingTrajectory.putIfAbsent(entry.trajectory, () => []).add(entry);
      return;
    }
    final TrajectoryOnRecord record = (
      id: entry.trajectory,
      suit: trajectory.suit,
      post: _postEndpointWithWriter(
        postEndpointOf[entry.trajectory],
        webAddressPosts,
        pinnedBodyPosts,
      ),
    );
    switch (ProposalToDecide.read(entry.recorded, record)) {
      case final NotAProposalToDecide notAProposal:
        say('${notAProposal.id.hex}: proposal unreadable: ${notAProposal.why}');
        await writeRefusal(notAProposal.refused());
      case final ProposalToDecide proposal:
        // Deciding draws a post through its writer, which reads
        // model-written text. A throw there must refuse this proposal:
        // left uncaught it stops the service before anything is written,
        // and the restart reconsiders the same proposal and throws again.
        FlightDirectorDecisionOnAction? decidedOrNull(
          FlightDirectorDecisionOnAction Function() decide,
        ) {
          try {
            return decide();
          } on Object catch (error, stack) {
            say('${entry.id.hex}: deciding threw, refusing: $error\n$stack');
            return null;
          }
        }

        final decided = decidedOrNull(
          () => proposal.decided(
            agency: agency,
            validUntil: now().toUtc().add(allowValidFor),
            // Nothing yet tracks which entries on the trajectory's chain
            // block a change, so nothing is ever blocked.
            blocked: const <BlockingEntry>{},
            modelDriverOf: modelDriverOf,
            onRead: (path) => onRead(entry.trajectory, path),
            onWrite: (action) => onWrite(entry.trajectory, action),
            onRun: (action) => onRun(entry.trajectory, trajectory.suit, action),
            onWebRequests: (action) => onWebRequests(entry.trajectory, action),
            onFetch: (action) => onFetch(entry.trajectory, action),
            onModelCall: (action) => onModelCall(
              entry.trajectory,
              action,
              EntriesReadFromTrajectory(
                entry.trajectory,
                _entriesTheCallNames(
                  modelRequestEntriesOf[entry.trajectory] ?? const {},
                  action.requestEntry,
                ),
              ),
            ),
            onPost: (action) => onPost(entry.trajectory, action),
          ),
        );
        if (decided == null) {
          await writeRefusal(proposal.refusedAsDecidingFailed());
          return;
        }
        final DecisionNotKept notKept;
        switch (await trajectory.consider(decided)) {
          case AllowKept(entry: final kept, :final allow):
            expireUntaken(entry.id, kept, allow.validUntil);
            return;
          case DenyKept():
            return;
          case DecisionRefused(:final reason):
            notKept = reason;
        }
        answered.add(entry.id);
        final why = notKept.why;
        switch (notKept) {
          case DecisionNotKept.decidedElsewhere:
            final line =
                '${entry.id.hex}: the logbook keeps no decision on it now: '
                '$why';
            say(line);
            await writeLogbookEntry(line);
          case DecisionNotKept.bytesRefused:
            say('${entry.id.hex}: $why, refusing');
            await writeRefusal(proposal.refusedAsDecidingFailed());
          case DecisionNotKept.missionEnded ||
              DecisionNotKept.trajectoryClosed ||
              DecisionNotKept.noTrajectory:
            // The logbook keeps a deny where an allow can't attach, so the
            // loop waiting on this proposal is answered by one, with the
            // reason.
            final denied = decidedOrNull(
              () => proposal.decided(
                agency: agency,
                validUntil: now().toUtc(),
                blocked: const <BlockingEntry>{},
                modelDriverOf: modelDriverOf,
                onRead: (_) => Refuse(RefusedByRules(why)),
                onWrite: (_) => Refuse(RefusedByRules(why)),
                onRun: (_) => Refuse(RefusedByRules(why)),
                onWebRequests: (_) => Refuse(RefusedByRules(why)),
                onFetch: (_) => Refuse(RefusedByRules(why)),
                onModelCall: (_) => Refuse(RefusedByRules(why)),
                onPost: (_) => Refuse(RefusedByRules(why)),
              ),
            );
            final deniedWritten = switch (denied) {
              null => const DecisionRefused(DecisionNotKept.bytesRefused),
              final denied => await trajectory.consider(denied),
            };
            switch (deniedWritten) {
              case DecisionKept():
                say('${entry.id.hex}: denied, since $why');
              case DecisionRefused(reason: DecisionNotKept.decidedElsewhere):
                say('${entry.id.hex}: decided elsewhere before its deny');
              case DecisionRefused(
                reason: DecisionNotKept.bytesRefused ||
                    DecisionNotKept.missionEnded ||
                    DecisionNotKept.trajectoryClosed ||
                    DecisionNotKept.noTrajectory,
              ):
                await writeRefusal(proposal.refusedAsDecidingFailed());
            }
        }
    }
  }

  // Finishes [open], a decision on [proposal] that no outcome or take
  // followed before a restart: a deny is answered now, an allow expired
  // if no driver takes it in time.
  Future<void> answerOpen(EntryId proposal, _OpenDecision open) async {
    switch (open) {
      case _OpenDeny(:final decision, :final why):
        final answeredNow = await writeOutcomeExtending(
          proposed: proposal,
          extending: decision,
          result: NothingRan(why),
        );
        answered.add(proposal);
        say(
          answeredNow
              ? '${proposal.hex}: denied before a restart, answered now'
              : '${proposal.hex}: denied before a restart, answered elsewhere',
        );
      case _OpenAllow(:final decision, :final validUntil):
        say(
          '${proposal.hex}: allowed before a restart and not yet taken, '
          'expiring it if no driver takes it',
        );
        expireUntaken(proposal, decision, validUntil);
    }
  }

  // Every proposal goes through here once the backlog is in: skipped if
  // already answered, finished if it was decided but never answered,
  // decided otherwise.
  Future<void> considerUnlessAnswered(_Buffered entry) async {
    if (answered.contains(entry.id)) {
      say('${entry.id.hex}: already answered, skipping');
      return;
    }
    if (taken.contains(entry.id)) {
      say('${entry.id.hex}: taken by its driver, which answers it');
      return;
    }
    switch (decidedUnanswered.remove(entry.id)) {
      case null:
        await consider(entry);
      case final open && (_OpenDeny() || _OpenAllow()):
        await answerOpen(entry.id, open);
    }
  }

  /// [id] just became buildable (or, for the unreadable-admission case
  /// below, is now known never to be): reconsider every proposal
  /// [consider] held for it.
  Future<void> releaseAwaiting(TrajectoryId id) async {
    final waiting = awaitingTrajectory.remove(id);
    if (waiting == null) return;
    for (final entry in waiting) {
      await considerUnlessAnswered(entry);
    }
  }

  /// [id] will never get rules or suit now: refuse everything [consider]
  /// already held for it, and mark it so a proposal considered for the
  /// first time after this point is refused immediately rather than held.
  Future<void> refuseAwaiting(
    TrajectoryId id,
    TrajectoryNeverDecided because,
  ) async {
    deadTrajectory[id] = because;
    final waiting = awaitingTrajectory.remove(id);
    if (waiting == null) return;
    for (final entry in waiting) {
      say('${entry.id.hex}: ${because.why}, refusing');
      await writeRefusal(
        FlightDirectorRefusalOfUndecidedEntry.onTrajectoryNeverDecided(
          entry.recorded,
          because,
        ),
      );
    }
  }

  // Merged with [drainOn] rather than watched separately: this loop only
  // ever awaits one thing at a time (every
  // branch below ends in an await before the next item is pulled), so a
  // signal here — arriving in the merged order, same as any other item —
  // is enough. [_Drain] breaks the loop once whatever was already
  // in-flight finishes; nothing after it is ever pulled or started.
  //
  // Not [StreamGroup.merge]: it ends only once every stream given to it
  // ends, and [drainOn]'s default never does on its own — a clean end of
  // [subscribe()] (the logbook service stopping) would then leave this
  // loop open, reading nothing, with systemd seeing the process as still
  // active instead of restarting it. [_mergeUntilFirstEnds] ends as soon
  // as either does, the same as a bare `await for` over [subscribe()]
  // alone did before [drainOn] was merged in.
  final merged = _mergeUntilFirstEnds(
    subscribe(),
    StreamGroup.merge<Object>([
      drainOn.map((_) => const _Drain()),
      dueExpiries.stream,
    ]),
  );

  try {
    await for (final raw in merged) {
      if (raw is _Drain) {
        say('flight director: draining (stop signal received)');
        break;
      }
      if (raw is _ExpiryDue) {
        final proposed = raw.proposed;
        if (answered.contains(proposed) || taken.contains(proposed)) continue;
        try {
          if (await writeOutcomeExtending(
            proposed: proposed,
            extending: raw.decision,
            result: allowExpired,
          )) {
            answered.add(proposed);
            say('${proposed.hex}: no driver took it, answered as expired');
          } else {
            say('${proposed.hex}: another entry extends it, left to that');
          }
        } on LogbookRefused catch (e) {
          if (e.reach != RefusalReach.tooEarly) rethrow;
          // The logbook's clock hasn't passed validUntil yet.
          expireAfter(_backoff(raw.attempt), raw.again);
        }
        continue;
      }
      if (raw is! Subscribed) continue;
      final item = raw;
      // Indexed before any kind-specific handling, whatever its body holds, so
      // a malformed proposal is still found on its trajectory and refused
      // there, answering the loop waiting on it.
      if (item case Entry(:final id, :final trajectory)) {
        entryIndex.add(id, trajectory: trajectory);
      }
      switch (item) {
        case CaughtUp():
          caughtUp = true;
          say('flight director: live');
          for (final (:entry, :choice, :trajectory) in bufferedChoices) {
            if (judgedChoices.contains(entry)) {
              say('${entry.hex}: already judged, skipping');
            } else {
              await judgeCallSettingsChoice(entry, choice, trajectory);
            }
          }
          bufferedChoices.clear();
          for (final entry in buffered) {
            await considerUnlessAnswered(entry);
          }
          buffered.clear();
          // Decisions whose proposal was never buffered (the gate shut, or
          // its trajectory no longer live) are finished here. Answering one
          // runs nothing, so chain ownership doesn't matter.
          final open = [...decidedUnanswered.entries];
          decidedUnanswered.clear();
          for (final MapEntry(key: proposal, value: decision) in open) {
            await answerOpen(proposal, decision);
          }

        case Entry(
              :final kind,
              :final id,
              :final entryId,
              recorded: final recorded,
            )
            when kind == _admittedKind:
          switch (readForTrajectoryFollowers<TrajectoryMakeup, RulesTable>(
            recorded,
            logbookId: id,
            trajectoryMakeup: _readMakeup,
            rulesTable: RulesTable.fromJson,
          )) {
            case TrajectoryStarts<TrajectoryMakeup, RulesTable>(
              event: final event,
              trajectory: final trajectoryId,
              address: final address,
              containingAddress: final containingAddress,
              trajectoryMakeup: final makeup,
              postEndpoint: final postEndpoint,
            ):
              rulesOf[trajectoryId] = makeup;
              postEndpointOf[trajectoryId] = postEndpoint;
              final at = (
                address: address,
                containingAddress: containingAddress,
              );
              atOf[trajectoryId] = at;
              onTrajectoryStarted?.call(
                trajectoryId,
                at,
                makeup,
                entryId,
                postEndpoint,
              );
              await admit(event, trajectoryId);
              if (build(trajectoryId) != null) {
                await releaseAwaiting(trajectoryId);
              }
            case EventGoesOnTrajectory<TrajectoryMakeup, RulesTable>(
              event: final event,
              trajectory: final trajectoryId,
            ):
              await admit(event, trajectoryId);
            case EventJoinsMission<TrajectoryMakeup, RulesTable>():
            case EventNotAdmittedRead<TrajectoryMakeup, RulesTable>():
            case NotADecision<TrajectoryMakeup, RulesTable>():
              break;
            case UnreadableForTrajectoryFollowers<TrajectoryMakeup, RulesTable>(
              :final why,
            ):
              // is_docking_station_api's own doc on UnreadableForTrajectoryFollowers
              // says a rules-enforcing reader "must stop" here; safe to skip
              // instead specifically because this trajectory can never get real
              // rules now — TrajectoryId.startedBy(entryId) is a pure hash,
              // readable even though the JSON it names wasn't, so whatever
              // consider() is holding for it is refused immediately rather
              // than left waiting on rules that will never arrive.
              final line = '${id.hex}: admitted entry unreadable: $why';
              say(line);
              await writeLogbookEntry(line);
              await refuseAwaiting(
                TrajectoryId.startedBy(entryId),
                TrajectoryNeverDecided.admissionUnreadable,
              );
            case MissionEndedRead<TrajectoryMakeup, RulesTable>():
            case TrajectoryClosedRead<TrajectoryMakeup, RulesTable>():
            case RulesVersionRead<TrajectoryMakeup, RulesTable>():
            case CallSettingsChosenRead<TrajectoryMakeup, RulesTable>():
              // kind == _admittedKind, so readForTrajectoryFollowers only ever
              // reaches its event-admitted-to-mission branch here; that branch
              // never returns any of these cases.
              assert(
                false,
                'event-admitted-to-mission entry read unexpectedly',
              );
          }

        case Entry(:final kind, :final id, recorded: final recorded)
            when kind == _rulesVersionKind:
          switch (readForTrajectoryFollowers<TrajectoryMakeup, RulesTable>(
            recorded,
            logbookId: id,
            trajectoryMakeup: _readMakeup,
            rulesTable: RulesTable.fromJson,
          )) {
            case RulesVersionRead<TrajectoryMakeup, RulesTable>(
              version: final version,
              table: final table,
            ):
              say('flight director: rules version ${version.hex} in force');
              currentRulesVersion = RulesVersion(version, table);
              onRulesVersion?.call(currentRulesVersion);
            case UnreadableForTrajectoryFollowers<TrajectoryMakeup, RulesTable>(
              :final why,
            ):
              // A rules version that can't be read may be a withdrawal, so
              // the rules before it no longer hold: every action is refused
              // as having no rules entry until a readable version arrives.
              final line = '${id.hex}: rules-version entry unreadable: $why';
              say(line);
              await writeLogbookEntry(line);
              currentRulesVersion = null;
              onRulesVersion?.call(null);
            case TrajectoryStarts<TrajectoryMakeup, RulesTable>():
            case EventGoesOnTrajectory<TrajectoryMakeup, RulesTable>():
            case EventJoinsMission<TrajectoryMakeup, RulesTable>():
            case EventNotAdmittedRead<TrajectoryMakeup, RulesTable>():
            case NotADecision<TrajectoryMakeup, RulesTable>():
            case MissionEndedRead<TrajectoryMakeup, RulesTable>():
            case TrajectoryClosedRead<TrajectoryMakeup, RulesTable>():
            case CallSettingsChosenRead<TrajectoryMakeup, RulesTable>():
              // kind == _rulesVersionKind, so readForTrajectoryFollowers only
              // ever reaches its rules-version branch here.
              assert(false, 'rules-version entry read unexpectedly');
          }

        case Entry(:final kind, :final id, :final body)
            when kind == _assignedKind:
          final assigned = UsersAssignedToTrajectory.parse(body);
          if (assigned == null) {
            final line = '${id.hex}: not a users-assigned-to-trajectory entry';
            say(line);
            await writeLogbookEntry(line);
            break;
          }
          // Safe to trust with no check here: the logbook's sender table
          // refuses this kind from anyone but trajectory_runner's own user,
          // and refuses a second assignment for one trajectory
          // (users-assigned-again), so every entry reaching this point is
          // the one writer's one assignment.
          suitOf[assigned.trajectory] = assigned.suit;
          if (build(assigned.trajectory) != null) {
            await releaseAwaiting(assigned.trajectory);
          }

        case Entry(:final kind, :final id, recorded: final recorded)
            when kind == _trajectoryClosedKind:
          // Matters only for a trajectory without rules and suit yet. One
          // already built decides any later proposal as usual: the logbook
          // still takes a deny on a closed trajectory, and refuses an allow,
          // which [consider] treats as answered.
          final closed = switch (readForTrajectoryFollowers<
            TrajectoryMakeup,
            RulesTable
          >(
            recorded,
            logbookId: id,
            trajectoryMakeup: _readMakeup,
            rulesTable: RulesTable.fromJson,
          )) {
            TrajectoryClosedRead<TrajectoryMakeup, RulesTable>(
              trajectory: final trajectory,
            ) =>
              trajectory,
            TrajectoryStarts<TrajectoryMakeup, RulesTable>() ||
            EventGoesOnTrajectory<TrajectoryMakeup, RulesTable>() ||
            EventJoinsMission<TrajectoryMakeup, RulesTable>() ||
            EventNotAdmittedRead<TrajectoryMakeup, RulesTable>() ||
            MissionEndedRead<TrajectoryMakeup, RulesTable>() ||
            NotADecision<TrajectoryMakeup, RulesTable>() ||
            RulesVersionRead<TrajectoryMakeup, RulesTable>() ||
            CallSettingsChosenRead<TrajectoryMakeup, RulesTable>() ||
            UnreadableForTrajectoryFollowers<TrajectoryMakeup, RulesTable>() =>
              null,
          };
          if (closed == null) {
            final line = '${id.hex}: not a trajectory-closed entry';
            say(line);
            await writeLogbookEntry(line);
            break;
          }
          // A closed trajectory's model calls can no longer be allowed.
          modelRequestEntriesOf.remove(closed);
          if (trajectories.containsKey(closed)) break;
          await refuseAwaiting(
            closed,
            TrajectoryNeverDecided.closedBeforeRulesAndSuit,
          );

        case Entry(:final kind, :final id, :final body)
            when kind == _decisionKind:
          final parsed = DecisionBody.parse(body);
          if (parsed == null) {
            final line = '${id.hex}: not a decision entry body';
            say(line);
            await writeLogbookEntry(line);
            break;
          }
          // A decision attaches to its proposal by naming it, and the
          // logbook checked that name when it kept the entry.
          final proposal = EntryId.parse(parsed.proposal.hex)!; // same digest
          proposalOfChainEntry[id] = proposal;
          if (!answered.contains(proposal) && !taken.contains(proposal)) {
            decidedUnanswered[proposal] = _openDecision(id, parsed.head, body);
          }

        case Entry(:final kind, :final id, :final previous)
            when kind == _takeKind:
          // The logbook keeps a take only as the first entry extending an
          // allow, from a user of that allow's driver, so the chain says
          // whose allow was taken. The driver answers it from here.
          final proposal = switch (previous) {
            null => null,
            final previous => proposalOfChainEntry[previous],
          };
          if (proposal == null) {
            say('${id.hex}: take of no decision this service read, skipping');
            break;
          }
          proposalOfChainEntry[id] = proposal;
          taken.add(proposal);
          decidedUnanswered.remove(proposal);

        case Entry(:final kind, :final id, :final previous, :final body)
            when kind == _resultKind:
          // The logbook keeps an outcome only on a decision's chain, so the
          // chain says which proposal it answers. One on a chain this
          // service never read a decision for answers nothing it decided.
          final proposal = switch (previous) {
            null => null,
            final previous => proposalOfChainEntry[previous],
          };
          if (proposal == null) {
            say(
              '${id.hex}: outcome on no decision this service read, skipping',
            );
            break;
          }
          try {
            final claimed = readOutcomeOfProposedAction(utf8.decode(body));
            if (claimed != null && claimed.proposed != proposal) {
              final line =
                  '${id.hex}: outcome names ${claimed.proposed.hex} but '
                  'answers ${proposal.hex} by its chain';
              say(line);
              await writeLogbookEntry(line);
            }
          } on FormatException {
            // Its body is the writer's own business; its chain still says
            // the proposal is answered.
          }
          answered.add(proposal);
          decidedUnanswered.remove(proposal);

        case Entry(:final kind, :final id, recorded: final recorded)
            when kind == _callSettingsChosenKind:
          switch (readForTrajectoryFollowers<TrajectoryMakeup, RulesTable>(
            recorded,
            logbookId: id,
            trajectoryMakeup: _readMakeup,
            rulesTable: RulesTable.fromJson,
          )) {
            case CallSettingsChosenRead<TrajectoryMakeup, RulesTable>(
              entry: final entry,
              choice: final choice,
            ):
              choiceOrder.putIfAbsent(entry, () => choiceOrder.length);
              final trajectoryId = admittedEventOf[choice.event];
              if (trajectoryId == null) {
                say(
                  '${id.hex}: call-settings-chosen names an event with no '
                  'admission yet, held until it has one',
                );
                choicesAwaitingAdmission
                    .putIfAbsent(choice.event, () => [])
                    .add((entry: entry, choice: choice));
                break;
              }
              await takeChoice(entry, choice, trajectoryId);
            case UnreadableForTrajectoryFollowers<TrajectoryMakeup, RulesTable>(
              :final why,
            ):
              final line =
                  '${id.hex}: call-settings-chosen entry unreadable: $why';
              say(line);
              await writeLogbookEntry(line);
            case TrajectoryStarts<TrajectoryMakeup, RulesTable>():
            case EventGoesOnTrajectory<TrajectoryMakeup, RulesTable>():
            case EventJoinsMission<TrajectoryMakeup, RulesTable>():
            case EventNotAdmittedRead<TrajectoryMakeup, RulesTable>():
            case NotADecision<TrajectoryMakeup, RulesTable>():
            case MissionEndedRead<TrajectoryMakeup, RulesTable>():
            case TrajectoryClosedRead<TrajectoryMakeup, RulesTable>():
            case RulesVersionRead<TrajectoryMakeup, RulesTable>():
              // kind == _callSettingsChosenKind, so readForTrajectoryFollowers
              // only ever reaches its call-settings-chosen branch here.
              assert(false, 'call-settings-chosen entry read unexpectedly');
          }

        case Entry(:final kind, :final id, :final body)
            when kind == _allowedCallSettingsChoiceKind:
          // Rebuilds judgedChoices and newestAllowedChoiceOf from the
          // backlog after a restart; on the live path this merely repeats
          // what judgeCallSettingsChoice already noted synchronously the
          // moment it wrote this exact entry — a model call decided before
          // this entry's own subscription echo arrives back must not run
          // under a stale choice, so that path can't wait for this one.
          final allowed = _decodeAllowedCallSettingsChoice(body);
          if (allowed == null) {
            final line =
                '${id.hex}: not a flight-director-allowed-call-settings-choice entry';
            say(line);
            await writeLogbookEntry(line);
            break;
          }
          judgedChoices.add(allowed.choice);
          noteAllowedChoice(allowed.trajectoryId, (
            entry: EntryId.parse(id.hex)!,
            allowed: allowed,
          ));

        case Entry(:final kind, :final id, :final body)
            when kind == _refusedCallSettingsChoiceKind:
          final refused = _decodeRefusedCallSettingsChoice(body);
          if (refused == null) {
            final line =
                '${id.hex}: not a flight-director-refused-call-settings-choice entry';
            say(line);
            await writeLogbookEntry(line);
            break;
          }
          judgedChoices.add(refused.choice);

        case Entry(
              :final kind,
              :final id,
              :final entryId,
              recorded: final recorded,
            )
            when kind == _proposedKind:
          final onTrajectory = entryIndex.trajectoryOf(id);
          if (onTrajectory == null) {
            // Not on any live trajectory's chain: either stale, or the
            // logbook hasn't yet been made to enforce that a trajectory's
            // chain takes entries only from its own loop user. Ignored
            // rather than acted on under an unchecked claim of whose it is.
            say('${id.hex}: proposed entry is on no live trajectory, skipping');
            break;
          }
          // The proposals gate: without proposalsEnabled, chain ownership is
          // unconfirmed, so a loop user writing onto another trajectory's
          // chain would be acted on as that trajectory's own. Ignored
          // outright, not even buffered, while it's off.
          if (!proposalsEnabled) break;
          final entry = _Buffered(
            id: entryId,
            recorded: recorded,
            trajectory: onTrajectory,
          );
          if (caughtUp) {
            await considerUnlessAnswered(entry);
          } else {
            buffered.add(entry);
          }

        case Entry(
              :final kind,
              :final entryId,
              :final trajectory,
              recorded: final recorded,
            )
            when kind == _modelRequestKind || kind == _modelRequestPieceKind:
          // Kept only when the logbook says whose chain it is on: a model
          // call on a trajectory is checked against these alone.
          if (trajectory != null) {
            modelRequestEntriesOf.putIfAbsent(trajectory, () => {})[entryId] =
                recorded;
          }

        case Entry(:final kind, :final id, :final body)
            when kind == _servingKind:
          // The logbook takes a serving entry only from a user of the driver
          // its head names, so a program driver's folder is its own.
          final DriverProcessServing serving;
          try {
            serving = DriverProcessServing.fromEntryBody(body);
          } on FormatException catch (e) {
            final line = '${id.hex}: driver-process-serving unreadable: $e';
            say(line);
            await writeLogbookEntry(line);
            break;
          }
          switch (serving) {
            case ProgramDriverProcessServing(
              :final user,
              :final run,
              :final programsFolder,
            ):
              onProgramDriverServing?.call(user, run, programsFolder);
            case OtherDriverProcessServing():
              break;
          }

        case Entry(:final kind, :final id, :final body)
            when kind == _stoppedKind:
          final DriverProcessStopped stopped;
          try {
            stopped = DriverProcessStopped.fromEntryBody(body);
          } on FormatException catch (e) {
            final line = '${id.hex}: driver-process-stopped unreadable: $e';
            say(line);
            await writeLogbookEntry(line);
            break;
          }
          if (ProgramDriver.named(stopped.driver)?.user case final user?) {
            onProgramDriverStopped?.call(user, stopped.run);
          }

        case Entry():
          // Every other kind: not ours to act on.
          break;
      }
    }
  } finally {
    for (final timer in waitingExpiries) {
      timer.cancel();
    }
    await dueExpiries.close();
  }
}
