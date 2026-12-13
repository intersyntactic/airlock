/// One agent's own trajectory, and what writes its decided actions to the
/// logbook. Deciding is `is_airlock_api`'s [ProposalToDecide.decided];
/// carrying an allow out is the work of the driver that takes it from the
/// logbook. The airlock never runs one itself.
library;

import 'dart:async';

import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart';
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_pool_user_vocabulary/is_pool_user_vocabulary.dart' show Suit;
import 'package:is_shapes/is_shapes.dart' show TrajectoryId;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart'
    show Origin, WebPath;

/// Writes what the airlock decided about an action, and how a decision with
/// no driver's answer ended, to the logbook.
abstract interface class DecidesActionsAndWritesToTheLogbook {
  /// Keeps [decision] in the logbook, returning null. A driver can take an
  /// allow only once it is kept.
  ///
  /// Returns why not instead when the logbook will never keep this
  /// decision. Any other error thrown here ends the call.
  Future<DecisionNotKept?> writeDecision(AirlockDecisionOnAction decision);

  /// Keeps [result], which [resultAsJson] holds as its program's codec
  /// writes it, as the outcome extending [decision]: a deny's
  /// [NothingRan]. The continuation sees [result] only once it is kept; an
  /// error thrown here ends the call. Returns false when another outcome
  /// answers the proposal instead.
  Future<bool> writeResult(
    AirlockDecisionOnAction decision,
    Outcome<Object> result, {
    required Object? resultAsJson,
  });

  /// Answers [decision], an allow no driver has taken, with [allowExpired]
  /// extending it. Returns false when another entry extends it first,
  /// which is a driver's take. Throws `LogbookRefused` with
  /// `RefusalReach.tooEarly` while the logbook's clock has not passed the
  /// allow's `validUntil`, so the caller writes it again later.
  Future<bool> writeExpired(AirlockDecisionOnAction decision);
}

/// The answer to an allow no driver took before its `validUntil` passed.
/// Nothing ran, so the model may propose it again.
const allowExpired = NothingRan('no driver took it before its allow expired');

/// Why the logbook will never keep a decision on a proposal.
enum DecisionNotKept {
  /// The proposal already has a decision, kept first.
  decidedElsewhere('it already has a decision'),

  /// Its mission ended, so an allow can no longer attach.
  missionEnded('its mission ended'),

  /// Its trajectory closed, so an allow can no longer attach.
  trajectoryClosed('its trajectory closed'),

  /// No trajectory owns it, so an allow has nothing to attach to.
  noTrajectory('no trajectory owns it'),

  /// The logbook refused the decision's bytes, too large or not the shape
  /// a decision needs; a different decision may still be kept.
  bytesRefused('the logbook could not keep its decision');

  const DecisionNotKept(this.why);

  final String why;
}

/// One agent's own trajectory: the line its actions are proposed on.
///
/// [suit] is the OS user its programs and file actions run as, which
/// deciding binds into each allow for that suit's driver.
final class Trajectory {
  Trajectory({required this.id, required this._airlock, required this.suit});

  /// Names this trajectory in every entry written for it.
  final TrajectoryId id;

  /// The OS user this path's programs and file actions run as. One per
  /// path, kept for the path's life.
  final Suit suit;

  final DecidesActionsAndWritesToTheLogbook _airlock;
  final _decisions = StreamController<AirlockDecisionOnAction>.broadcast(
    sync: true,
  );
  final _results =
      StreamController<
        ({AirlockDecisionOnAction decision, Outcome<Object> result})
      >.broadcast(sync: true);

  /// Each decision once the logbook has kept it.
  Stream<AirlockDecisionOnAction> get decisions => _decisions.stream;

  /// Each deny's outcome once the logbook has kept it, with the decision it
  /// follows. An allow's outcome is written by the driver that takes it,
  /// or by the airlock once it expires untaken, so it never appears here.
  Stream<({AirlockDecisionOnAction decision, Outcome<Object> result})>
  get results => _results.stream;

  /// [decided], already decided by `is_airlock_api`'s
  /// [ProposalToDecide.decided], written to the logbook. A deny is
  /// answered here with [NothingRan]. An allow is left for its driver to
  /// take; the caller expires it if none does.
  ///
  /// Returns null, or why the logbook will never keep a decision on this
  /// proposal; then nothing more is written.
  Future<DecisionNotKept?> consider(AirlockDecisionOnAction decided) async {
    if (await _airlock.writeDecision(decided) case final refused?) {
      return refused;
    }
    _decisions.add(decided);
    switch (decided.decision) {
      case Deny(:final why):
        final Outcome<Object> result = NothingRan(why);
        if (await _airlock.writeResult(
          decided,
          result,
          resultAsJson: result.toJson((_) => null),
        )) {
          _results.add((decision: decided, result: result));
        }
      case Allow():
        break;
    }
    return null;
  }
}

/// [writers], each claiming the addresses it writes replies to, so the
/// airlock can pick the one writer for a [RepliesWithPinnedBodyFields]
/// endpoint by its origin and path — several services can share this
/// endpoint kind (Slack's and WhatsApp's both pin fields in the body,
/// never the address).
final class PinnedBodyReplyWriters {
  const PinnedBodyReplyWriters._(this._byAddress);

  final Map<({Origin origin, WebPath path}), WritesPinnedBodyReplyRequests>
  _byAddress;

  /// [writers] indexed by address; null when two name the same one, since
  /// the airlock then has no way to pick between them.
  static PinnedBodyReplyWriters? of(
    Iterable<WritesPinnedBodyReplyRequests> writers,
  ) {
    final byAddress =
        <({Origin origin, WebPath path}), WritesPinnedBodyReplyRequests>{};
    for (final writer in writers) {
      for (final address in writer.addresses) {
        if (byAddress.containsKey(address)) return null;
        byAddress[address] = writer;
      }
    }
    return PinnedBodyReplyWriters._(byAddress);
  }

  /// The writer for [to], when one claims its address; null otherwise.
  WritesPinnedBodyReplyRequests? writerFor(RepliesWithPinnedBodyFields to) =>
      _byAddress[(origin: to.origin, path: to.path)];
}
