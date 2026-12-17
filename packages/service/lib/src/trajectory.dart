/// One agent's own trajectory, and what writes its decided actions to the
/// logbook. Deciding is [ProposalToDecide.decided];
/// carrying an allow out is the work of the driver that takes it from the
/// logbook. The flight director never runs one itself.
library;

import 'dart:async';

import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show PostsWithPinnedBodyFields, WritesPinnedBodyPostRequests;
import 'package:is_flight_director_deciding/is_flight_director_deciding.dart'
    show ProposalToDecide;
import 'package:is_flight_director_entries/is_flight_director_entries.dart'
    show FlightDirectorDecisionOnAction;
import 'package:is_node_vocabulary/is_node_vocabulary.dart' show TrajectoryId;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show Suit;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart'
    show Origin, WebPath;

import 'flight_director.dart' show DecisionKept, DecisionWrite, DenyKept;

/// Writes what the flight director decided about an action, and how a decision with
/// no driver's answer ended, to the logbook.
abstract interface class DecidesActionsAndWritesToTheLogbook {
  /// Keeps [decision] in the logbook, returning the entry it is kept as. A
  /// driver can take an allow only once it is kept.
  ///
  /// Returns why not instead when the logbook will never keep this
  /// decision. Any other error thrown here ends the call.
  Future<DecisionWrite> writeDecision(FlightDirectorDecisionOnAction decision);

  /// Answers [denied]'s proposal with its deny's [NothingRan], extending
  /// the entry the deny was kept as. Returns the outcome once it is kept;
  /// null when another outcome answers the proposal instead. An error
  /// thrown here ends the call.
  Future<NothingRan?> answerDeny(DenyKept denied);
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
  Trajectory({required this.id, required this._writer, required this.suit});

  /// Names this trajectory in every entry written for it.
  final TrajectoryId id;

  /// The OS user this path's programs and file actions run as. One per
  /// path, kept for the path's life.
  final Suit suit;

  final DecidesActionsAndWritesToTheLogbook _writer;
  final _decisions = StreamController<FlightDirectorDecisionOnAction>.broadcast(
    sync: true,
  );
  final _results =
      StreamController<
        ({FlightDirectorDecisionOnAction decision, Outcome<Object> result})
      >.broadcast(sync: true);

  /// Each decision once the logbook has kept it.
  Stream<FlightDirectorDecisionOnAction> get decisions => _decisions.stream;

  /// Each deny's outcome once the logbook has kept it, with the decision it
  /// follows. An allow's outcome is written by the driver that takes it,
  /// or by the flight director once it expires untaken, so it never appears here.
  Stream<({FlightDirectorDecisionOnAction decision, Outcome<Object> result})>
  get results => _results.stream;

  /// [decided], already decided by [ProposalToDecide.decided], written to the logbook. A deny is
  /// answered here with [NothingRan]. An allow is left for its driver to
  /// take; the caller expires it if none does, extending the entry it was
  /// kept as.
  ///
  /// Returns what the logbook made of [decided]; when it refused it,
  /// nothing more is written.
  Future<DecisionWrite> consider(FlightDirectorDecisionOnAction decided) async {
    final written = await _writer.writeDecision(decided);
    if (written is DecisionKept) _decisions.add(decided);
    if (written case final DenyKept denied) {
      if (await _writer.answerDeny(denied) case final result?) {
        _results.add((decision: decided, result: result));
      }
    }
    return written;
  }
}

/// [writers], each claiming the addresses it writes posts to, so the
/// flight director can pick the one writer for a [PostsWithPinnedBodyFields]
/// endpoint by its origin and path — several services can share this
/// endpoint kind (Slack's and WhatsApp's both pin fields in the body,
/// never the address).
final class PinnedBodyPostWriters {
  const PinnedBodyPostWriters._(this._byAddress);

  final Map<({Origin origin, WebPath path}), WritesPinnedBodyPostRequests>
  _byAddress;

  /// [writers] indexed by address; null when two name the same one, since
  /// the flight director then has no way to pick between them.
  static PinnedBodyPostWriters? of(
    Iterable<WritesPinnedBodyPostRequests> writers,
  ) {
    final byAddress =
        <({Origin origin, WebPath path}), WritesPinnedBodyPostRequests>{};
    for (final writer in writers) {
      for (final address in writer.addresses) {
        if (byAddress.containsKey(address)) return null;
        byAddress[address] = writer;
      }
    }
    return PinnedBodyPostWriters._(byAddress);
  }

  /// The writer for [to], when one claims its address; null otherwise.
  WritesPinnedBodyPostRequests? writerFor(PostsWithPinnedBodyFields to) =>
      _byAddress[(origin: to.origin, path: to.path)];
}
