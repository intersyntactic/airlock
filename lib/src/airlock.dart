import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:async/async.dart' show StreamGroup;
import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show
        RepliesThroughDriverToAddress,
        RepliesUnderWebAddress,
        RepliesWithPinnedBodyFields,
        ReplyEndpoint;
import 'package:is_docking_station_api/is_docking_station_api.dart'
    show CallSettingsChosen;
import 'package:is_docking_station_api/trajectory_followers.dart'
    show
        CallSettingsChosenRead,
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
import 'package:is_file_request_vocabulary/is_file_request_vocabulary.dart'
    show FileRequest;
import 'package:is_flight_rules/is_flight_rules.dart';
import 'package:is_logbook_client/is_logbook_client.dart'
    show CaughtUp, Entry, Subscribed;
import 'package:is_logbook_format/is_logbook_format.dart'
    show
        AllowHead,
        DecisionBody,
        DecisionHead,
        DenyHead,
        Kind,
        RefusedDecidedAgain,
        RefusedMissionEnded,
        RefusedTrajectoryClosed;
import 'package:is_model_vocabulary/is_model_vocabulary.dart'
    show ModelSignInName;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_pool_user_vocabulary/is_pool_user_vocabulary.dart' show Suit;

import 'decide_reach.dart' show CallChoiceDecision;
import 'entry_index.dart';
import 'logbook_client.dart';
import 'trajectory.dart';

/// A [DecidesActionsAndWritesToTheLogbook] that sends what it decides and
/// the entries that follow to `is_logbook`'s one writer, over a
/// [LogbookClient].
///
/// Deciding itself is `is_airlock_api`'s own [ProposalToDecide.decided],
/// called before a [Trajectory] is ever reached (see `runAirlockService`'s
/// own `consider`): this type only ever writes what was already decided,
/// and what became of it.
///
/// [entryOn] is given as a function, since following the logbook for what
/// it holds is genuinely this package's to build (see
/// lib/src/entry_index.dart), but is not this type's own concern.
final class Airlock implements DecidesActionsAndWritesToTheLogbook {
  /// [sleep] is what [writeResult] waits on between retries of a failed
  /// write, the real clock by default — passed in so a test can make it
  /// return at once instead of actually waiting out a backoff.
  Airlock(this._logbook, {required this._entryOn, this._sleep = _delay});

  final SendsToTheLogbook _logbook;
  final Future<Outcome<({String kind, String body})>> Function(
    TrajectoryId trajectory,
    EntryId entry,
  )
  _entryOn;
  final Future<void> Function(Duration duration) _sleep;

  /// The logbook entry [writeDecision] wrote for a decision, so
  /// [writeResult] can extend its chain without a second write naming it
  /// by anything other than being the same object [Trajectory.consider]
  /// passes to both calls in turn.
  final _decisionHash = <AirlockDecisionOnAction, ObjectId>{};

  @override
  Future<Outcome<({String kind, String body})>> entryOn(
    TrajectoryId trajectory,
    EntryId entry,
  ) => _entryOn(trajectory, entry);

  /// Writes [decision] under [AirlockDecisionOnAction.kind], as
  /// [AirlockDecisionOnAction.toEntryBody] encodes it: `is_logbook`'s own
  /// design is that nothing checks a decision as it runs, so a person
  /// reads its one JSON line instead.
  ///
  /// A refusal that says this proposal can never take a decision is
  /// returned, not thrown, so one proposal can't stop the service. Any
  /// other refusal, such as a sender table that doesn't let this user
  /// write decisions, is wrong for every proposal, so it still throws.
  @override
  Future<DecisionNotKept?> writeDecision(
    AirlockDecisionOnAction decision,
  ) async {
    try {
      _decisionHash[decision] = await _logbook.send(
        AirlockDecisionOnAction.kind,
        decision.toEntryBody(),
      );
      return null;
    } on LogbookRefused catch (e) {
      if (e.refusal case RefusedDecidedAgain()) {
        return DecisionNotKept.decidedElsewhere;
      }
      if (e.refusal case RefusedMissionEnded()) {
        return DecisionNotKept.missionEnded;
      }
      if (e.refusal case RefusedTrajectoryClosed()) {
        return DecisionNotKept.trajectoryClosed;
      }
      rethrow;
    }
  }

  /// Writes [result] extending [decision]'s chain.
  ///
  /// A result answering a proposal is what an action returns, kept in
  /// the logbook once: [outcomeOfProposedActionToJson], under
  /// [outcomeOfProposedActionKind]: the loop's `propose()` is waiting to
  /// decode exactly that back, and a human line there would leave it
  /// waiting forever instead of failing loudly.
  ///
  /// The action already ran by the time this is called, so its effect —
  /// a web request sent, a program started — cannot be undone by failing
  /// to record it. A [LogbookFailed] write (the logbook unreachable, or
  /// no telling whether it landed) retries with backoff until it answers,
  /// rather than crashing the whole service and risking the restart that
  /// re-decides and re-runs the same action (task 39, Nick's fix 24 Nov):
  /// retrying this exact write is safe even if the first attempt actually
  /// landed, since [LogbookClient.send] already treats [AlreadyRecorded]
  /// as success. A [LogbookRefused] write is a different problem — these
  /// exact bytes were never going in — so that still propagates at once.
  @override
  Future<void> writeResult(
    AirlockDecisionOnAction decision,
    Outcome<Object> result, {
    required Object? resultAsJson,
  }) async {
    final previous = _decisionHash.remove(decision);
    if (previous == null) {
      throw StateError(
        '${decision.trajectoryId}: writeResult called before writeDecision',
      );
    }
    final body = jsonEncode(
      outcomeOfProposedActionToJson(decision.proposed, resultAsJson),
    );
    final encoded = utf8.encode(body);
    for (var attempt = 0; ; attempt++) {
      try {
        await _logbook.send(
          outcomeOfProposedActionKind,
          encoded,
          previous: previous,
        );
        return;
      } on LogbookFailed {
        await _sleep(_backoff(attempt));
      }
    }
  }

  /// Writes [request] as a [fileRequestGrantedKind] entry extending
  /// [decision]'s chain, naming [suit], and clears [decision] from
  /// [_decisionHash]: a grant gets no [writeResult] of its own, so
  /// nothing here is left to leak. Unlike [writeResult], a failed write
  /// is not retried — nothing has run yet, so a restart that decides and
  /// grants again costs one extra line, never a second file action.
  @override
  Future<void> writeFileGrant(
    AirlockDecisionOnAction decision,
    Suit suit,
    FileRequest request,
  ) async {
    final previous = _decisionHash.remove(decision);
    if (previous == null) {
      throw StateError(
        '${decision.trajectoryId}: writeFileGrant called before writeDecision',
      );
    }
    await _logbook.send(
      fileRequestGrantedKind,
      utf8.encode(
        jsonEncode(fileRequestGrantedToJson(decision.proposed, suit, request)),
      ),
      previous: previous,
    );
  }

  /// Answers [proposed] with [result], extending [extending]: a decision
  /// found with no outcome after it on a restart, or a file grant (or the
  /// `file-request-taken` extending it) whose suit stopped serving before
  /// answering. [result] carries no success value: whatever was never
  /// carried out is [NothingRan], and whatever may or may not have been
  /// is [StoppedPartway] with `done: null`, never safe to retry as if
  /// nothing ran.
  ///
  /// The logbook's tip check makes this mutually exclusive with any other
  /// outcome: if one landed first, [extending] is no longer the tip, and
  /// this throws [LogbookNotTip], which means "already answered
  /// elsewhere". A [LogbookFailed] write is retried with backoff until it
  /// answers, as in [writeResult]: the same bytes sent again are kept
  /// once.
  Future<void> writeOutcomeExtending({
    required EntryId proposed,
    required ObjectId extending,
    required Outcome<Never> result,
  }) async {
    final body = utf8.encode(
      jsonEncode(
        outcomeOfProposedActionToJson(proposed, result.toJson((_) => null)),
      ),
    );
    for (var attempt = 0; ; attempt++) {
      try {
        await _logbook.send(
          outcomeOfProposedActionKind,
          body,
          previous: extending,
        );
        return;
      } on LogbookFailed {
        await _sleep(_backoff(attempt));
      }
    }
  }

  /// Writes [refusal], the deny on an entry this package never decided,
  /// then the outcome extending it, so the loop waiting on that entry is
  /// answered rather than left waiting. The logbook refuses an outcome
  /// with no decision under it, so the deny goes first. A restart between
  /// the two writes the deny again, which comes back as the same entry.
  Future<void> writeRefusal(AirlockRefusalOfUndecidedEntry refusal) async {
    final denial = await _logbook.send(
      AirlockDecisionOnAction.kind,
      refusal.toEntryBody(),
    );
    await _logbook.send(
      outcomeOfProposedActionKind,
      utf8.encode(jsonEncode(refusal.outcomeToJson())),
      previous: denial,
    );
  }

  /// Writes [line] under [skippedMalformedEntryKind], for a historical
  /// entry [runAirlockService] skipped rather than crash-looping on: same
  /// "nothing checks it as it runs, a person reads it" pattern as
  /// [AirlockDecisionOnAction]'s own kind.
  Future<void> writeLogbookEntry(String line) async {
    await _logbook.send(skippedMalformedEntryKind, utf8.encode(line));
  }

  /// Writes [allowed] as its own [AirlockAllowedCallSettingsChoice.kind]
  /// entry: a fresh chain no trajectory owns, same as every other
  /// decision this package keeps. Returns the entry's own id, what
  /// [CallChoiceDecision.entry] names wherever this choice governs a
  /// later model call.
  Future<EntryId> writeAllowedCallSettingsChoice(
    AirlockAllowedCallSettingsChoice allowed,
  ) async {
    final id = await _logbook.send(
      AirlockAllowedCallSettingsChoice.kind,
      utf8.encode(jsonEncode(allowed.toJson())),
    );
    return EntryId.parse(id.hex)!;
  }

  /// Writes [refused] as its own [AirlockRefusedCallSettingsChoice.kind]
  /// entry: a kind of its own, never a case of
  /// [AirlockAllowedCallSettingsChoice], so reading the newest allowed
  /// choice can never pick up a refusal.
  Future<void> writeRefusedCallSettingsChoice(
    AirlockRefusedCallSettingsChoice refused,
  ) async {
    await _logbook.send(
      AirlockRefusedCallSettingsChoice.kind,
      utf8.encode(jsonEncode(refused.toJson())),
    );
  }
}

/// A historical entry [runAirlockService] skipped instead of crashing on,
/// so systemd's restart-and-replay does not die on the same entry forever
/// (Nick's name, 18 Nov).
const skippedMalformedEntryKind = 'skipped-malformed-entry';

/// [endpoint] paired with the one module writer that can draw a reply for
/// its own kind, as `is_airlock_api`'s own [TrajectoryOnRecord.reply]
/// wants it; null when there is no endpoint, or no writer claims the one
/// there is — a reply to an endpoint this trajectory has no writer for
/// runs nothing, [ProposalToDecide.decided] denying it the same way as a
/// trajectory with no endpoint at all.
ReplyEndpointWithWriter? _replyEndpointWithWriter(
  ReplyEndpoint? endpoint,
  WritesReplyRequests<RepliesUnderWebAddress>? webAddressReplies,
  PinnedBodyReplyWriters? pinnedBodyReplies,
) => switch (endpoint) {
  null => null,
  final RepliesUnderWebAddress to => switch (webAddressReplies) {
    null => null,
    final writer => UnderWebAddressWithWriter(to, writer),
  },
  final RepliesWithPinnedBodyFields to => switch (pinnedBodyReplies?.writerFor(
    to,
  )) {
    null => null,
    final writer => PinnedBodyWithWriter(to, writer),
  },
  // No driver sends a reply through a driver yet (is_airlock_api's own
  // design); still paired with its endpoint so a reply to it is denied as
  // NoDriverForReplyEndpoint, not read as "no endpoint at all".
  final RepliesThroughDriverToAddress to => ThroughDriverEndpoint(to),
};

Future<void> _delay(Duration duration) => Future<void>.delayed(duration);

DateTime _readTheSystemClock() => DateTime.now();

/// How long [writeResult] waits before its (0-indexed) [attempt]th retry:
/// 200ms, doubling each time, capped at 30s so a long-down logbook is
/// still checked regularly rather than ever less often. [attempt] is
/// clamped before shifting, so a long outage can't shift it into
/// overflow.
Duration _backoff(int attempt) =>
    Duration(milliseconds: 200 << attempt.clamp(0, 7));

/// The outcome for a decision found with none after it, as on a restart
/// after the airlock stopped between the two writes. Nothing ran after a
/// deny. After an allow, whether it ran is unknown, so it must never be
/// read as safe to retry.
Outcome<Never> _answerAfterRestart(DecisionHead head, Uint8List body) =>
    switch (head) {
      AllowHead() => const StoppedPartway(
        why:
            'the airlock stopped after allowing it, before recording '
            'what came of it',
        done: null,
      ),
      DenyHead() => NothingRan(_whyDenied(body)),
    };

/// The words a deny entry gives for itself, whichever of the two deny
/// shapes [body] holds.
String _whyDenied(Uint8List body) {
  try {
    return AirlockRefusalOfUndecidedEntry.readFromHistory(body).why.why;
  } on FormatException {
    // Not a refusal, so a deny by the rules.
  }
  try {
    if (AirlockDecisionOnAction.readFromHistory(body).decision case Deny(
      :final why,
    )) {
      return why;
    }
  } on FormatException {
    // Unreadable past its head; the head alone says it was denied.
  }
  return 'the airlock denied it';
}

final _admittedKind = Kind.parse('event-admitted-to-mission')!;
final _rulesVersionKind = Kind.parse('rules-version')!;
final _assignedKind = Kind.parse('users-assigned-to-trajectory')!;
final _proposedKind = Kind.parse(ActionProposedByAgentLoop.kind)!;
final _resultKind = Kind.parse(outcomeOfProposedActionKind)!;
final _decisionKind = Kind.parse(AirlockDecisionOnAction.kind)!;
final _fileRequestGrantedKind = Kind.parse(fileRequestGrantedKind)!;
final _fileDriverServingKind = Kind.parse('file-driver-serving')!;
final _fileDriverStoppedKind = Kind.parse('file-driver-stopped')!;
final _fileRequestTakenKind = Kind.parse('file-request-taken')!;
final _trajectoryClosedKind = Kind.trajectoryClosed;
final _modelRequestKind = Kind.parse(ModelRequestFromPieces.kind)!;
final _modelRequestPieceKind = Kind.parse(ModelRequestPiece.kind)!;
final _callSettingsChosenKind = Kind.parse('call-settings-chosen')!;
final _allowedCallSettingsChoiceKind = Kind.parse(
  AirlockAllowedCallSettingsChoice.kind,
)!;
final _refusedCallSettingsChoiceKind = Kind.parse(
  AirlockRefusedCallSettingsChoice.kind,
)!;

/// Every kind the airlock reads from the logbook. Pass to
/// [LogbookReader.subscribe]'s `kinds` so the airlock asks for exactly
/// what it uses, instead of `*`: once the logbook's read socket grants by
/// kind, a reader that still asked for everything would be refused outright
/// rather than just denied the kinds it has no grant for.
final kindsTheAirlockReads = {
  _admittedKind,
  _rulesVersionKind,
  _assignedKind,
  _proposedKind,
  _resultKind,
  _decisionKind,
  _fileRequestGrantedKind,
  _fileDriverServingKind,
  _fileDriverStoppedKind,
  _fileRequestTakenKind,
  _trajectoryClosedKind,
  _modelRequestKind,
  _modelRequestPieceKind,
  _callSettingsChosenKind,
  _allowedCallSettingsChoiceKind,
  _refusedCallSettingsChoiceKind,
};

/// Merged into [runAirlockService]'s subscription to mean "stop here":
/// its own type, never mistaken for a real [Subscribed] item.
final class _Drain {
  const _Drain();
}

/// [a] and [b], interleaved as each fires — but, unlike [StreamGroup.merge],
/// ending as soon as either one does, the same as a bare `await for` over
/// [a] alone would. [runAirlockService] relies on this: [a] (the logbook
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
/// than eagerly here, so [runAirlockService]'s default for [drainOn] can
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
/// is_airlock_api's own type, not is_logbook's — equal in value, never in
/// type. is_shapes is removing [EntryId.of] (0.7.0, once every caller has
/// moved off); nothing here hashes `recorded` for an [EntryId] anymore.

/// `users-assigned-to-trajectory`'s body: logbook-07 confirmed the shape,
/// fixed by the logbook and refused in any other (loop_launcher's task 16
/// is to hold this type for both sides so neither keeps a copy; written to
/// the exact shape until then).
final class _Assigned {
  const _Assigned({required this.trajectory, required this.suit});

  final TrajectoryId trajectory;
  final Suit suit;
}

_Assigned? _decodeAssigned(Uint8List body) {
  final Object? json;
  try {
    json = jsonDecode(utf8.decode(body));
  } on FormatException {
    return null;
  }
  if (json
      case {
        'trajectory': final String trajectory,
        'mission': final String _,
        'loopUser': final String _,
        'suit': final String suit,
      }
      when json.length == 4) {
    return switch ((TrajectoryId.parse(trajectory), Suit.parse(suit))) {
      (final t?, final s?) => _Assigned(trajectory: t, suit: s),
      _ => null,
    };
  }
  return null;
}

/// [fileRequestGrantedToJson]'s `proposed` and `suit` fields, read back;
/// null when [body] is not that shape. [runAirlockService] never reads
/// its `request`: that is the file driver's alone to carry out.
({EntryId proposed, Suit suit})? _decodeFileRequestGranted(Uint8List body) {
  final Object? json;
  try {
    json = jsonDecode(utf8.decode(body));
  } on FormatException {
    return null;
  }
  if (json
      case {
        'proposed': final String proposed,
        'suit': final String suit,
        'request': final Object? _,
      }
      when json.length == 3) {
    return switch ((EntryId.parse(proposed), Suit.parse(suit))) {
      (final p?, final s?) => (proposed: p, suit: s),
      _ => null,
    };
  }
  return null;
}

/// `file-driver-serving`'s `suit` and `run` fields, read back; null when
/// [body] is not exactly that shape. `run` is systemd's own
/// `$INVOCATION_ID` for this run of the unit — a fresh 128-bit id each
/// time, opaque here, compared only for equality, never parsed: it is
/// what tells two same-suit servings apart when the logbook would
/// otherwise dedupe two root entries of one kind and one body to a
/// single one (file_driver's own fix, found testing this).
({Suit suit, String run})? _decodeFileDriverServing(Uint8List body) {
  final Object? json;
  try {
    json = jsonDecode(utf8.decode(body));
  } on FormatException {
    return null;
  }
  if (json case {'suit': final String suit, 'run': final String run}
      when json.length == 2) {
    return switch (Suit.parse(suit)) {
      final s? => (suit: s, run: run),
      null => null,
    };
  }
  return null;
}

/// `file-driver-stopped`'s `suit` and `run` fields, read back; null when
/// [body] is not exactly that shape. `result` (systemd's own
/// `$SERVICE_RESULT`) is checked for shape but never read further: why
/// a suit stopped serving doesn't change how its pending grants are
/// answered. `run` is the same opaque id [_decodeFileDriverServing]
/// reads: a stopped only ends the serving with the same run, never a
/// run it has already been superseded by.
({Suit suit, String run})? _decodeFileDriverStopped(Uint8List body) {
  final Object? json;
  try {
    json = jsonDecode(utf8.decode(body));
  } on FormatException {
    return null;
  }
  if (json
      case {
        'suit': final String suit,
        'run': final String run,
        'result': final String _,
      }
      when json.length == 3) {
    return switch (Suit.parse(suit)) {
      final s? => (suit: s, run: run),
      null => null,
    };
  }
  return null;
}

/// `file-request-taken`'s `proposed` field, read back; null when [body]
/// is not exactly that shape.
EntryId? _decodeFileRequestTaken(Uint8List body) {
  final Object? json;
  try {
    json = jsonDecode(utf8.decode(body));
  } on FormatException {
    return null;
  }
  return switch (json) {
    {'proposed': final String proposed} when json.length == 1 => EntryId.parse(
      proposed,
    ),
    _ => null,
  };
}

/// One `file-request-granted` entry [runAirlockService] has not yet seen
/// answered: [suit]'s own driver, until its [taken] is seen too, then
/// whichever of the driver's own outcome or [endServing]'s reaches the
/// logbook first.
final class _PendingFileGrant {
  _PendingFileGrant({required this.suit, required this.grant});

  final Suit suit;

  /// The grant entry's own id: what an outcome extends when [taken] is
  /// never seen — the driver never reached it.
  final ObjectId grant;

  /// The `file-request-taken` entry's own id, once one names this
  /// grant's `proposed`: what an outcome extends instead, since the
  /// driver may have carried the request out before stopping.
  ObjectId? taken;
}

/// [body] read as an [AirlockAllowedCallSettingsChoice]; null when it is
/// not valid UTF-8, not JSON, or not that shape.
AirlockAllowedCallSettingsChoice? _decodeAllowedCallSettingsChoice(
  Uint8List body,
) {
  try {
    return AirlockAllowedCallSettingsChoice.fromJson(
      JsonObject.decode(utf8.decode(body)),
    );
  } on FormatException {
    return null;
  }
}

/// [body] read as an [AirlockRefusedCallSettingsChoice]; null when it is
/// not valid UTF-8, not JSON, or not that shape.
AirlockRefusedCallSettingsChoice? _decodeRefusedCallSettingsChoice(
  Uint8List body,
) {
  try {
    return AirlockRefusedCallSettingsChoice.fromJson(
      JsonObject.decode(utf8.decode(body)),
    );
  } on FormatException {
    return null;
  }
}

/// One `proposed` entry, held from the backlog until it is known whether
/// [runAirlockService] already answered it in an earlier run.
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

/// Runs the airlock until [subscribe]'s stream ends, which it never
/// should: the caller treats a return as the logbook going away.
///
/// "The airlock has no door of its own" (lib/src/proposal.dart, 0.7.1): a
/// loop never reaches this service directly. It only ever follows the
/// logbook — this function is [Airlock] running itself as the logbook's
/// own subscriber, never the other way round; nothing subscribes to the
/// airlock.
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
/// A decision starts a chain no trajectory owns (the logbook refuses any
/// other write there as `not-owner`, since only a trajectory's own loop
/// user may extend its chain — airlock-api-04 and teams-module-e2, 17 Nov),
/// so the logbook's tip check gives this function no "one decision per
/// proposal" for free. It rebuilds which proposals already have an answer
/// from the logbook itself before deciding anything new, by reading every
/// `outcome-of-proposed-action` entry's `proposed` in the backlog first.
///
/// [driversFor] picks a trajectory's drivers from its own suit — the web
/// driver and the model driver (`AsksTheModel`) are the same for every
/// trajectory, but the program driver is suit-specific (one
/// `program-open@`/`program-contained@` process per suit, on its own
/// socket); the `files` slot stays `null` always — an allowed file action
/// is granted to a separate program instead of running through a driver
/// here (see the grant case below).
///
/// Nothing is decided until the backlog has fully arrived ([CaughtUp]):
/// every `proposed` entry found before then is held in [_Buffered] rather
/// than acted on immediately, since a later `returned` entry in that same
/// backlog may show it was already answered in an earlier run of this
/// service. Once caught up, every still-unanswered buffered proposal is
/// considered, in the logbook's order, and every later one is considered as
/// it arrives.
///
/// [proposalsEnabled] is the hard gate task 20 asked for: until the logbook
/// enforces that a trajectory's chain takes entries only from its own loop
/// user, any loop user could write a `proposed` entry onto any trajectory's
/// chain, and the airlock would act on it as that trajectory's own. While
/// it is false, every `proposed` entry is ignored outright — not buffered,
/// not considered, not counted as answered — and only `rules`/`suit`
/// bookkeeping from `admitted`/`assigned` still runs. Flip it only once
/// chain ownership is confirmed live (infra-5e's `AIRLOCK_PROPOSALS_ENABLED`).
///
/// An allow is valid for [allowValidFor] from the time [now] gives when it
/// is decided.
Future<void> runAirlockService({
  required Stream<Subscribed> Function() subscribe,
  required DecidesActionsAndWritesToTheLogbook airlock,
  required Drivers Function(Suit suit) driversFor,
  required bool proposalsEnabled,
  required EntryIndex entryIndex,
  required Future<void> Function(AirlockRefusalOfUndecidedEntry refusal)
  writeRefusal,
  required Future<void> Function(String line) writeLogbookEntry,
  required Future<void> Function({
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
    ReplyEndpoint? replyEndpoint,
  )?
  onTrajectoryStarted,
  void Function(RulesVersion? version)? onRulesVersion,
  void Function(TrajectoryId trajectory, CallChoiceDecision decision)?
  onCallSettingsChosen,
  required Future<EntryId> Function(AirlockAllowedCallSettingsChoice allowed)
  writeAllowedCallSettingsChoice,
  required Future<void> Function(AirlockRefusedCallSettingsChoice refused)
  writeRefusedCallSettingsChoice,
  required ModelDriver? Function(ModelSignInName signIn) modelDriverOf,
  required ReadRuling Function(TrajectoryId trajectory, Reads reach) onRead,
  required WriteRuling Function(TrajectoryId trajectory, Writes reach) onWrite,
  required StartRuling Function(TrajectoryId trajectory, Starts reach) onStart,
  required WebRequestsRuling Function(
    TrajectoryId trajectory,
    MakesWebRequests reach,
  )
  onWebRequests,
  required FetchRuling Function(TrajectoryId trajectory, FetchesFromWeb reach)
  onFetch,
  required ModelCallRuling Function(
    TrajectoryId trajectory,
    CallsTheModel reach,
  )
  onModelCall,
  required ReplyRuling Function(
    TrajectoryId trajectory,
    RepliesToOwnConversation reach,
  )
  onReply,
  WritesReplyRequests<RepliesUnderWebAddress>? webAddressReplies,
  PinnedBodyReplyWriters? pinnedBodyReplies,
  Stream<void> drainOn = const _WatchesProcessSigterm(),
  Duration allowValidFor = const Duration(minutes: 5),
  DateTime Function() now = _readTheSystemClock,
}) async {
  final rulesOf = <TrajectoryId, TrajectoryMakeup>{};
  final suitOf = <TrajectoryId, Suit>{};
  final replyEndpointOf = <TrajectoryId, ReplyEndpoint?>{};
  final trajectories = <TrajectoryId, Trajectory>{};
  final answered = <EntryId>{};
  final buffered = <_Buffered>[];
  var caughtUp = false;

  // The proposal each decision chain answers, by every entry on it this
  // service reads (the decision, its file grant, the grant's taken), so
  // an outcome's proposal comes from the chain it extends, not from what
  // its body claims.
  final proposalOfChainEntry = <ObjectId, EntryId>{};

  // A decision with no outcome after it yet: what to answer its proposal
  // with if the backlog ends that way, which happens when the service
  // stopped between the two writes. The logbook keeps one decision per
  // proposal, so deciding it again would be refused.
  final decidedUnanswered =
      <EntryId, ({ObjectId decision, Outcome<Never> answer})>{};

  // The file-grants-through-the-logbook design: a suit's driver is
  // serving, under its own run (systemd's `$INVOCATION_ID`, opaque
  // here), from its own `file-driver-serving` entry until the
  // `file-driver-stopped` naming that same run. A new `serving` for a
  // different run ends whichever run was open before it, even with no
  // `stopped` in between (a power loss) — a `stopped` for a run that
  // isn't the one open never ends anything, since it is already-stale.
  // Rebuilt from the backlog the same way as [answered], before
  // anything is decided.
  final openRunOf = <Suit, String>{};

  // Keyed by `proposed`, not by suit: an outcome answering a grant (the
  // driver's own, or [endServing]'s) names only `proposed`, so removing
  // it from here never needs to know which suit it was.
  final pendingFileGrants = <EntryId, _PendingFileGrant>{};

  // [suitIsServing] is [openRunOf.containsKey] bound once rather than
  // rebuilt per call, so every trajectory the suit builds shares the
  // one live map.
  bool suitIsServing(Suit suit) => openRunOf.containsKey(suit);

  // A suit's driver stopped serving (explicitly, or because a new run
  // superseded it with no stopped in between): every grant of [suit]'s
  // still pending gets the answer its own tip decides — [NothingRan]
  // extending the grant itself, or [StoppedPartway] extending its
  // `taken`, since the driver may have carried the request out before
  // stopping. An outcome refused as not the tip, because the driver's
  // own landed first, is the design's "mutually exclusive" rule working
  // as meant.
  Future<void> endServing(Suit suit) async {
    final pending = [
      for (final entry in pendingFileGrants.entries)
        if (entry.value.suit == suit) entry,
    ];
    for (final MapEntry(key: proposed, value: grant) in pending) {
      final taken = grant.taken;
      try {
        await writeOutcomeExtending(
          proposed: proposed,
          extending: taken ?? grant.grant,
          result: taken == null
              ? NothingRan('no file driver is serving $suit')
              : const StoppedPartway(
                  why: 'the file driver stopped before answering',
                  done: null,
                ),
        );
      } on LogbookNotTip {
        say(
          '${proposed.hex}: not answered as $suit stopped serving: '
          'the driver\'s own outcome landed first',
        );
      } on LogbookRefused catch (e) {
        say(
          '${proposed.hex}: refused answering it as $suit stopped serving — $e',
        );
      }
      pendingFileGrants.remove(proposed);
    }
    openRunOf.remove(suit);
  }

  // Call-settings judging: the trajectory a relayed event's
  // own admission named it onto — the choice names only the event, never
  // the trajectory itself (is_docking_station_api's own design) — and
  // each trajectory's own conversation address, duplicated from what
  // [onTrajectoryStarted] already reports, since [GrantsReaches] keeps
  // its own copy privately and judging needs one here too.
  final admittedEventOf = <ObjectId, TrajectoryId>{};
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
  // [ChoiceAllowed] row, written as [AirlockAllowedCallSettingsChoice]
  // and noted as the trajectory's newest allowed choice; refused
  // otherwise, written as [AirlockRefusedCallSettingsChoice] and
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
        AirlockRefusedCallSettingsChoice(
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
        final allowed = AirlockAllowedCallSettingsChoice(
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
          AirlockRefusedCallSettingsChoice(
            trajectoryId: trajectoryId,
            choice: entry,
            chooser: choice.chooser,
            reason: ChooserIsOnNoList(rules: version),
          ),
        );
      case NoRowCoversChoice(person: final person, version: final version):
        await writeRefusedCallSettingsChoice(
          AirlockRefusedCallSettingsChoice(
            trajectoryId: trajectoryId,
            choice: entry,
            chooser: choice.chooser,
            reason: NoRowLetsPersonChoose(person, rules: version),
          ),
        );
    }
  }

  // Case A (task 55): a proposal whose trajectory has no rules or suit
  // *yet* is not the same as one that never will. Held here instead of
  // answered Refused outright, it waits for whichever comes first: the
  // trajectory's own admitted/assigned entries (released below, once
  // build() succeeds), or its trajectory-closed entry (refused below,
  // since nothing will ever decide it now). No timeout: a cap short enough
  // to matter would still have lost 20 Nov's DM, which answered 7 minutes
  // late; the loop waiting on an answer already just blocks, so a late
  // answer costs lateness, not silence.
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
    return trajectories[id] = Trajectory(
      id: id,
      drivers: driversFor(suit),
      airlock: airlock,
      suit: suit,
      suitIsServing: suitIsServing,
      webAddressReplies: webAddressReplies,
      pinnedBodyReplies: pinnedBodyReplies,
    );
  }

  Future<void> consider(_Buffered entry) async {
    final dead = deadTrajectory[entry.trajectory];
    if (dead != null) {
      await writeRefusal(
        AirlockRefusalOfUndecidedEntry.onTrajectoryNeverDecided(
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
    final record = (
      id: entry.trajectory,
      suit: trajectory.suit,
      reply: _replyEndpointWithWriter(
        replyEndpointOf[entry.trajectory],
        webAddressReplies,
        pinnedBodyReplies,
      ),
    );
    switch (ProposalToDecide.read(entry.recorded, record)) {
      case final NotAProposalToDecide notAProposal:
        say('${notAProposal.id.hex}: proposal unreadable: ${notAProposal.why}');
        await writeRefusal(notAProposal.refused());
      case final ProposalToDecide proposal:
        final AirlockDecisionOnAction decided;
        // Deciding draws a reply through its writer, which reads
        // model-written text. A throw there must refuse this proposal:
        // left uncaught it stops the service before anything is written,
        // and the restart reconsiders the same proposal and throws again.
        try {
          decided = proposal.decided(
            validUntil: now().toUtc().add(allowValidFor),
            // Nothing yet tracks which entries on the trajectory's chain
            // block a change, so nothing is ever blocked.
            blocked: const <BlockingEntry>{},
            modelDriverOf: modelDriverOf,
            onRead: (reach) => onRead(entry.trajectory, reach),
            onWrite: (reach) => onWrite(entry.trajectory, reach),
            onStart: (reach) => onStart(entry.trajectory, reach),
            onWebRequests: (reach) => onWebRequests(entry.trajectory, reach),
            onFetch: (reach) => onFetch(entry.trajectory, reach),
            onModelCall: (reach) => onModelCall(entry.trajectory, reach),
            onReply: (reach) => onReply(entry.trajectory, reach),
          );
        } on Object catch (error, stack) {
          say('${entry.id.hex}: deciding threw, refusing: $error\n$stack');
          await writeRefusal(proposal.refusedAsDecidingFailed());
          return;
        }
        final notKept = await trajectory.consider(decided);
        if (notKept == null) return;
        answered.add(entry.id);
        // The logbook still keeps a deny after a close or a mission's end,
        // so the loop waiting on this proposal is answered by one, with
        // the reason. A proposal another process already decided is only
        // logged: its answer is elsewhere.
        final denyAgain = switch (notKept) {
          DecisionNotKept.decidedElsewhere => false,
          DecisionNotKept.missionEnded ||
          DecisionNotKept.trajectoryClosed => decided.decision is Allow,
        };
        final why = notKept.why;
        final denied = switch (denyAgain) {
          true => proposal.decided(
            validUntil: now().toUtc(),
            blocked: const <BlockingEntry>{},
            modelDriverOf: modelDriverOf,
            onRead: (_) => Refuse(RefusedByRules(why)),
            onWrite: (_) => Refuse(RefusedByRules(why)),
            onStart: (_) => Refuse(RefusedByRules(why)),
            onWebRequests: (_) => Refuse(RefusedByRules(why)),
            onFetch: (_) => Refuse(RefusedByRules(why)),
            onModelCall: (_) => Refuse(RefusedByRules(why)),
            onReply: (_) => Refuse(RefusedByRules(why)),
          ),
          false => null,
        };
        if (denied != null && await trajectory.consider(denied) == null) {
          say('${entry.id.hex}: denied, since $why');
          return;
        }
        final line =
            '${entry.id.hex}: the logbook keeps no decision on it now: $why';
        say(line);
        await writeLogbookEntry(line);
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
    final decided = decidedUnanswered.remove(entry.id);
    if (decided == null) {
      await consider(entry);
      return;
    }
    answered.add(entry.id);
    try {
      await writeOutcomeExtending(
        proposed: entry.id,
        extending: decided.decision,
        result: decided.answer,
      );
      say('${entry.id.hex}: decided before a restart, answered now');
    } on LogbookNotTip {
      say('${entry.id.hex}: decided before a restart, answered elsewhere');
    } on LogbookRefused catch (e) {
      final line =
          '${entry.id.hex}: decided before a restart, the logbook refused '
          'answering it: ${e.why}';
      say(line);
      await writeLogbookEntry(line);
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
        AirlockRefusalOfUndecidedEntry.onTrajectoryNeverDecided(
          entry.recorded,
          because,
        ),
      );
    }
  }

  // Merged with [drainOn] rather than watched separately (task 39, Nick's
  // fix 24 Nov): this loop only ever awaits one thing at a time (every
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
    drainOn.map((_) => const _Drain()),
  );

  await for (final raw in merged) {
    if (raw is _Drain) {
      say('airlock service: draining (stop signal received)');
      break;
    }
    if (raw is! Subscribed) continue;
    final item = raw;
    // Indexed by id before any kind-specific handling, so every entry —
    // not just the kinds this service has a case for — is findable by
    // EntryId for recordedOn. Its trajectory is the service's own stamp
    // (is_logbook 0.5.0, is_logbook_client 0.4.0), not walked here.
    //
    // A loop user may write any bytes under its own kinds, including
    // invalid UTF-8, and this runs for every entry before any
    // kind-specific handling gets a chance to refuse one cleanly.
    // allowMalformed would avoid the throw, but it replaces each bad byte
    // with U+FFFD and keeps going — a body whose JSON shape survives that
    // (an invalid byte inside an otherwise well-formed string value) would
    // then decode successfully with silently corrupted content, not get
    // refused the way every other malformed entry here is. An entry whose
    // body can't be decoded is still indexed, with an empty body:
    // trajectory/kind are the service's own stamp and this entry's own
    // header, neither of which utf8.decode's failure says anything about,
    // so ownership and liveness lookups (entryIndex.trajectoryOf) must
    // still see this entry — skipping the index entirely made a malformed
    // *proposed* entry read as "on no live trajectory" instead of
    // reaching consider()'s own rejection, which answers the loop waiting
    // on it. An empty body still refuses cleanly wherever a kind-specific
    // decoder reads it back as JSON (jsonDecode('') throws), so nothing
    // downstream can mistake it for real content.
    if (item case Entry(
      :final id,
      :final trajectory,
      :final kind,
      :final body,
    )) {
      String decoded;
      try {
        decoded = utf8.decode(body);
      } on FormatException {
        final line = '${id.hex}: body is not valid UTF-8';
        say(line);
        await writeLogbookEntry(line);
        decoded = '';
      }
      entryIndex.add(
        id,
        trajectory: trajectory,
        kind: kind.toString(),
        body: decoded,
      );
    }
    switch (item) {
      case CaughtUp():
        caughtUp = true;
        say('airlock service: live');
        for (final (:entry, :choice, :trajectory) in bufferedChoices) {
          if (judgedChoices.contains(entry)) {
            say('${entry.hex}: already judged, skipping');
          } else {
            await judgeCallSettingsChoice(entry, choice, trajectory);
          }
        }
        bufferedChoices.clear();
        if (proposalsEnabled) {
          for (final entry in buffered) {
            await considerUnlessAnswered(entry);
          }
        }
        buffered.clear();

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
          trajectoryMakeup: TrajectoryMakeup.fromJson,
          rulesTable: RulesTable.fromJson,
        )) {
          case TrajectoryStarts<TrajectoryMakeup, RulesTable>(
            event: final event,
            trajectory: final trajectoryId,
            address: final address,
            containingAddress: final containingAddress,
            trajectoryMakeup: final makeup,
            replyEndpoint: final replyEndpoint,
          ):
            rulesOf[trajectoryId] = makeup;
            replyEndpointOf[trajectoryId] = replyEndpoint;
            final at = (address: address, containingAddress: containingAddress);
            atOf[trajectoryId] = at;
            admittedEventOf[event] = trajectoryId;
            onTrajectoryStarted?.call(
              trajectoryId,
              at,
              makeup,
              entryId,
              replyEndpoint,
            );
            if (build(trajectoryId) != null) {
              await releaseAwaiting(trajectoryId);
            }
          case EventGoesOnTrajectory<TrajectoryMakeup, RulesTable>(
            event: final event,
            trajectory: final trajectoryId,
          ):
            admittedEventOf[event] = trajectoryId;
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
            assert(false, 'event-admitted-to-mission entry read unexpectedly');
        }

      case Entry(:final kind, :final id, recorded: final recorded)
          when kind == _rulesVersionKind:
        switch (readForTrajectoryFollowers<TrajectoryMakeup, RulesTable>(
          recorded,
          logbookId: id,
          trajectoryMakeup: TrajectoryMakeup.fromJson,
          rulesTable: RulesTable.fromJson,
        )) {
          case RulesVersionRead<TrajectoryMakeup, RulesTable>(
            version: final version,
            table: final table,
          ):
            say('airlock service: rules version ${version.hex} in force');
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
        final assigned = _decodeAssigned(body);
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
          trajectoryMakeup: TrajectoryMakeup.fromJson,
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
        if (!answered.contains(proposal)) {
          decidedUnanswered[proposal] = (
            decision: id,
            answer: _answerAfterRestart(parsed.head, body),
          );
        }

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
          say('${id.hex}: outcome on no decision this service read, skipping');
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
        pendingFileGrants.remove(proposal);

      case Entry(:final kind, :final id, :final body)
          when kind == _fileRequestGrantedKind:
        // A grant answers its proposal the same as a result does, so a
        // restart between the grant and its own outcome must not decide
        // the proposal again. It stays pending here too, so a suit
        // whose driver never takes it — or takes it and stops before
        // answering — still gets an outcome of its own.
        final granted = _decodeFileRequestGranted(body);
        if (granted == null) {
          final line = '${id.hex}: not a file-request-granted entry';
          say(line);
          await writeLogbookEntry(line);
          break;
        }
        proposalOfChainEntry[id] = granted.proposed;
        answered.add(granted.proposed);
        decidedUnanswered.remove(granted.proposed);
        pendingFileGrants[granted.proposed] = _PendingFileGrant(
          suit: granted.suit,
          grant: id,
        );

      case Entry(:final kind, :final id, :final body)
          when kind == _fileDriverServingKind:
        final serving = _decodeFileDriverServing(body);
        if (serving == null) {
          final line = '${id.hex}: not a file-driver-serving entry';
          say(line);
          await writeLogbookEntry(line);
          break;
        }
        // A new run with no stopped before it, as after a power loss,
        // still ends whichever run was open: every grant it left
        // pending gets its answer before this suit serves under the
        // new one. The same run arriving again (a write this service
        // itself already saw) changes nothing.
        final current = openRunOf[serving.suit];
        if (current != null && current != serving.run) {
          await endServing(serving.suit);
        }
        openRunOf[serving.suit] = serving.run;

      case Entry(:final kind, :final id, :final body)
          when kind == _fileDriverStoppedKind:
        final stopped = _decodeFileDriverStopped(body);
        if (stopped == null) {
          final line = '${id.hex}: not a file-driver-stopped entry';
          say(line);
          await writeLogbookEntry(line);
          break;
        }
        // Only ends the run it names: a stopped for a run already
        // superseded by a later serving is stale, and must never end
        // the one open now.
        if (openRunOf[stopped.suit] == stopped.run) {
          await endServing(stopped.suit);
        }

      case Entry(:final kind, :final id, :final previous, :final body)
          when kind == _fileRequestTakenKind:
        final proposed = _decodeFileRequestTaken(body);
        if (proposed == null) {
          final line = '${id.hex}: not a file-request-taken entry';
          say(line);
          await writeLogbookEntry(line);
          break;
        }
        // The grant it extends says which proposal it takes, not its body.
        // A taken on no grant this service read updates nothing; nor does
        // one whose grant is missing from pendingFileGrants, already
        // answered.
        final grantProposal = switch (previous) {
          null => null,
          final grant => proposalOfChainEntry[grant],
        };
        if (grantProposal == null) {
          say('${id.hex}: file-request-taken on no grant this service read');
          break;
        }
        if (grantProposal != proposed) {
          final line =
              '${id.hex}: file-request-taken names ${proposed.hex} but '
              'takes ${grantProposal.hex} by its chain';
          say(line);
          await writeLogbookEntry(line);
        }
        proposalOfChainEntry[id] = grantProposal;
        pendingFileGrants[grantProposal]?.taken = id;

      case Entry(:final kind, :final id, recorded: final recorded)
          when kind == _callSettingsChosenKind:
        switch (readForTrajectoryFollowers<TrajectoryMakeup, RulesTable>(
          recorded,
          logbookId: id,
          trajectoryMakeup: TrajectoryMakeup.fromJson,
          rulesTable: RulesTable.fromJson,
        )) {
          case CallSettingsChosenRead<TrajectoryMakeup, RulesTable>(
            entry: final entry,
            choice: final choice,
          ):
            choiceOrder.putIfAbsent(entry, () => choiceOrder.length);
            final trajectoryId = admittedEventOf[choice.event];
            if (trajectoryId == null) {
              final line =
                  '${id.hex}: call-settings-chosen names an event with no '
                  'admission on record, skipping';
              say(line);
              await writeLogbookEntry(line);
              break;
            }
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
              '${id.hex}: not an airlock-allowed-call-settings-choice entry';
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
              '${id.hex}: not an airlock-refused-call-settings-choice entry';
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
          // chain takes entries only from its own loop user (airlock-api-04,
          // 17 Nov: confirm this on the box). Ignored rather than acted on
          // under an unchecked claim of whose it is.
          say('${id.hex}: proposed entry is on no live trajectory, skipping');
          break;
        }
        // task 20's hard gate: without proposalsEnabled, chain ownership is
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

      case Entry():
        // Every other kind: not ours to act on.
        break;
    }
  }
}
