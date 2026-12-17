/// A client of `is_logbook`'s one writer service, over [LogbookWriter]
/// from `is_logbook_client` — the one reviewed client, not a hand-rolled
/// copy of its wire protocol.
///
/// Most entries this package sends start their own chain (`previous`
/// null): witnessing an arrival and writing a decision are each their
/// own, standalone fact. A result extends the decision it follows, which
/// [send]'s [previous] is for; only the agent loop appends to a trajectory's
/// own chain.
library;

import 'dart:typed_data';

import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show
        SenderWritableKind,
        RefusalWithoutDetail,
        RefusedDecidedAgain,
        RefusedDuplicate,
        RefusedHole,
        RefusedInUse,
        RefusedKindForUnreadUser,
        RefusedKindForUser,
        RefusedMissionEnded,
        RefusedNoUser,
        RefusedNotOneUser,
        RefusedNotTip,
        RefusedReadsNotOnTrajectory,
        RefusedTrajectoryClosed,
        RefusedUnknown,
        RefusedUsersAssignedAgain,
        RefusedWithoutDetail,
        WriteRefusal;

/// The writer refused the entry outright: nothing was added, so sending
/// it again (once whatever [why] names is fixed) is safe.
final class LogbookRefused implements Exception {
  const LogbookRefused(this.refusal);

  /// Why, as the writer said it: match on it to act on the reason.
  final WriteRefusal refusal;

  String get why => refusal.why;

  /// What [refusal] says about writes beyond this one, which decides how a
  /// writer answers it.
  RefusalReach get reach => switch (refusal) {
    RefusedDecidedAgain() ||
    RefusedNotTip() ||
    RefusedDuplicate() => RefusalReach.answeredElsewhere,
    RefusedMissionEnded() => RefusalReach.missionEnded,
    RefusedTrajectoryClosed() => RefusalReach.trajectoryClosed,
    RefusedUsersAssignedAgain() ||
    RefusedNoUser() ||
    RefusedNotOneUser() ||
    RefusedInUse() ||
    RefusedReadsNotOnTrajectory() => RefusalReach.theseBytes,
    RefusedUnknown() ||
    RefusedKindForUser() ||
    RefusedKindForUnreadUser() ||
    RefusedHole() => RefusalReach.everyWriteLikeIt,
    RefusedWithoutDetail(:final reason) => switch (reason) {
      RefusalWithoutDetail.parentUnowned => RefusalReach.noTrajectory,
      RefusalWithoutDetail.tooLarge ||
      RefusalWithoutDetail.noHeader ||
      RefusalWithoutDetail.missionEndedBody ||
      RefusalWithoutDetail.trajectoryClosedBody ||
      RefusalWithoutDetail.usersAssignedNotRoot ||
      RefusalWithoutDetail.noParent ||
      RefusalWithoutDetail.usersAssignedBody ||
      RefusalWithoutDetail.decisionBody ||
      RefusalWithoutDetail.outcomeNotRoot ||
      RefusalWithoutDetail.decisionNotRoot ||
      RefusalWithoutDetail.driverLine => RefusalReach.theseBytes,
      RefusalWithoutDetail.notYet ||
      RefusalWithoutDetail.takingDriverProcessAlive => RefusalReach.tooEarly,
      // Refusals of kinds the flight director never sends: a take, and a
      // driver-version-expected.
      RefusalWithoutDetail.expired ||
      RefusalWithoutDetail.takeBody ||
      RefusalWithoutDetail.takeUserNotSender ||
      RefusalWithoutDetail.driverVersionExpectedBody ||
      RefusalWithoutDetail.notOwner ||
      RefusalWithoutDetail.notInTheDriverUnit ||
      RefusalWithoutDetail.wrongVersion ||
      RefusalWithoutDetail.kindMayNotBeRoot ||
      RefusalWithoutDetail.kindMayNotFollow ||
      RefusalWithoutDetail.onceKindAgain ||
      RefusalWithoutDetail.notAUserOfTheDriver => RefusalReach.everyWriteLikeIt,
    },
  };

  @override
  String toString() => 'LogbookRefused: $why';
}

/// What a [LogbookRefused] says about writes beyond the one refused. Every
/// write in this package answers each of these the same way wherever it
/// can meet it; the switch in [LogbookRefused.reach] places each refusal
/// the logbook can give, so a new one has to be placed before it compiles.
enum RefusalReach {
  /// Another entry already holds this one's place: a second decision on a
  /// proposal, or an entry extending a chain that has moved on. The
  /// proposal is answered there.
  answeredElsewhere,

  /// An allow can never attach to this proposal, since its mission ended.
  /// A deny still can.
  missionEnded,

  /// An allow can never attach to this proposal, since its trajectory
  /// closed. A deny still can.
  trajectoryClosed,

  /// An allow can never attach to this proposal, since no trajectory owns
  /// it. A deny still can.
  noTrajectory,

  /// These bytes can't be kept: too large, or not the shape their kind
  /// needs. Different bytes in their place may be.
  theseBytes,

  /// The same write would be kept later.
  tooEarly,

  /// Every write like this one is refused: the sender table, a hole in the
  /// log, an entry this program read that the logbook no longer has, or a
  /// rule of the logbook this program breaks. Nothing goes on
  /// until someone fixes it.
  everyWriteLikeIt,
}

/// The entry went in, but the writer isn't sure its object did, or there
/// was no telling what happened at all (the socket unreachable, closed
/// early, or silent past the deadline). Sending the same bytes again is
/// safe, since the logbook keeps them once; sending the same fact as
/// different bytes could keep it twice.
final class LogbookFailed implements Exception {
  const LogbookFailed(this.why);

  final String why;

  @override
  String toString() => 'LogbookFailed: $why';
}

/// [previous] was no longer its chain's tip: another entry extended it
/// first, so this one was not added. Sending it again can never succeed.
final class LogbookNotTip implements Exception {
  const LogbookNotTip(this.previous);

  final ObjectId? previous;

  @override
  String toString() => 'LogbookNotTip: $previous is no longer the tip';
}

/// Sends one entry to `is_logbook`'s one writer: what [FlightDirectorEntryWriter] reaches
/// for, so a test can fake a transient failure without a real logbook.
/// [LogbookClient] is the real one.
abstract interface class SendsToTheLogbook {
  Future<ObjectId> send(
    SenderWritableKind kind,
    Uint8List body, {
    ObjectId? previous,
  });
}

final class LogbookClient implements SendsToTheLogbook {
  const LogbookClient(this.socketPath);

  /// The writer service's Unix socket.
  final String socketPath;

  /// Sends one entry of [kind] — a name the writer's sender table lists
  /// for this process's own user — with [body] as its payload, extending
  /// [previous]'s chain, or starting a new one when it is null. Returns
  /// the written entry's id.
  ///
  /// Throws [LogbookRefused], [LogbookNotTip] or [LogbookFailed] on
  /// anything but a plain success — never an id on a failure, since a
  /// caller that cannot tell
  /// the two apart could go on as though something had been written
  /// when nothing was, or send it again when it already had.
  /// [AlreadyRecorded] counts as success: these exact bytes, kind and
  /// previous are already in, by this call or an earlier one.
  @override
  Future<ObjectId> send(
    SenderWritableKind kind,
    Uint8List body, {
    ObjectId? previous,
  }) async {
    final result = await LogbookWriter(socketPath)
        .write(kind, body, previous: previous);
    return switch (result) {
      Written(:final entry) || AlreadyRecorded(:final entry) => entry,
      NotTip() => throw LogbookNotTip(previous),
      WriteRefused(:final refusal) => throw LogbookRefused(refusal),
      WriteFailed(:final why) => throw LogbookFailed(why),
      Unanswered(:final why) => throw LogbookFailed(why),
    };
  }
}
