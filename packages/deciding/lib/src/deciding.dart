import 'dart:convert' show utf8;
import 'dart:typed_data' show Uint8List;

import 'package:is_action_vocabulary/is_action_vocabulary.dart';
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart';
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show FileDriver, ModelDriver, ProgramDriver;
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_flight_rules/is_flight_rules.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart' show Kind;
import 'package:is_model_vocabulary/is_model_vocabulary.dart';
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show EntryId, TrajectoryId;
import 'package:is_program_request_vocabulary/is_program_request_vocabulary.dart';
import 'package:is_relative_path_vocabulary/is_relative_path_vocabulary.dart';
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart';
import 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart'
    show Agency, FileDriverUser, NumberedSuit, OneUser, ProgramDriverUser, Suit;
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';

// Deciding: the flight director reads a proposal with what it holds about
// the proposal's trajectory, asks the one callback for the proposal's kind
// for a ruling, and [ProposalToDecide.decided] builds the allow or the deny
// from the proposal's own action. A ruling carries no payload, destination
// or account: only what let the action through, its rules, and what was
// read.

/// What the flight director holds about a trajectory, read from its chain,
/// to decide a proposal on it: its `id`; the `suit` assigned once to the
/// programs started for it, which picks its file and program drivers; and where its posts go, the
/// endpoint the docking station admitted with the writer for that
/// endpoint's kind, null when it has none. Each is fixed for the
/// trajectory's life.
typedef TrajectoryOnRecord = ({
  TrajectoryId id,
  Suit suit,
  PostEndpointWithWriter? post,
});

/// A trajectory's post endpoint with the writer for its kind, so an
/// endpoint is never paired with another kind's writer.
sealed class PostEndpointWithWriter {
  const PostEndpointWithWriter();

  /// The endpoint the docking station recorded.
  PostEndpoint get to;
}

/// An endpoint under a web address, such as Teams', and its writer.
final class UnderWebAddressWithWriter extends PostEndpointWithWriter {
  const UnderWebAddressWithWriter(this.to, this.writer);

  @override
  final PostsUnderWebAddress to;

  final WritesPostRequests<PostsUnderWebAddress> writer;
}

/// An endpoint that pins its conversation in the body, such as Slack's,
/// and the writer the flight director picked for its address.
final class PinnedBodyWithWriter extends PostEndpointWithWriter {
  const PinnedBodyWithWriter(this.to, this.writer);

  @override
  final PostsWithPinnedBodyFields to;

  final WritesPinnedBodyPostRequests writer;
}

/// An endpoint a driver sends to, such as a WhatsApp linked device. No
/// driver sends one yet, so a post to it is denied.
final class ThroughDriverEndpoint extends PostEndpointWithWriter {
  const ThroughDriverEndpoint(this.to);

  @override
  final PostsThroughDriverToAddress to;
}

/// What reading a stored request as a proposal came to.
sealed class ReadToDecide {
  /// The stored request's id: what the logbook named it.
  EntryId get id;
}

/// A stored request that is not a proposal to decide, because [why]. The
/// flight director keeps [refused], then the outcome it gives, extending
/// it.
final class NotAProposalToDecide implements ReadToDecide {
  const NotAProposalToDecide._(this.id, this._stored, this.why);

  @override
  final EntryId id;

  /// The bytes [id] was worked out from.
  final Uint8List _stored;

  final String why;

  /// The flight director's deny on this entry.
  FlightDirectorRefusalOfUndecidedEntry refused() =>
      FlightDirectorRefusalOfUndecidedEntry.notAProposal(_stored, why);
}

/// A proposal the flight director is to decide, on [trajectory].
final class ProposalToDecide implements ReadToDecide {
  ProposalToDecide._(this.id, this._stored, this.trajectory, this._proposal);

  /// [storedRequest], the bytes the logbook stored (`<kind>`, `<previous>`,
  /// then the body), read as a proposal on [trajectory], or why it is not
  /// one. Its id is [ObjectId.of] those bytes, header and body together, as
  /// the logbook names the entry; never passed in.
  static ReadToDecide read(
    Uint8List storedRequest,
    TrajectoryOnRecord trajectory,
  ) {
    // A copy, so the bytes the id is worked out from are the bytes kept.
    final stored = Uint8List.fromList(storedRequest);
    final id = EntryId.parse(ObjectId.of(stored).hex)!; // same digest
    final first = stored.indexOf(0x0a);
    final second = first < 0 ? -1 : stored.indexOf(0x0a, first + 1);
    if (second < 0) {
      return NotAProposalToDecide._(id, stored, 'not a logbook request');
    }
    final String kind;
    final String body;
    try {
      kind = utf8.decode(Uint8List.sublistView(stored, 0, first));
      body = utf8.decode(Uint8List.sublistView(stored, second + 1));
    } on FormatException {
      return NotAProposalToDecide._(id, stored, 'not UTF-8');
    }
    if (Kind.parse(kind) != _proposalKind) {
      return NotAProposalToDecide._(id, stored, 'not a proposal');
    }
    return switch (ActionProposedByAgentLoop.read(body)) {
      Rejected(:final why) => NotAProposalToDecide._(id, stored, why),
      final ActionProposedByAgentLoop proposal => ProposalToDecide._(
        id,
        stored,
        trajectory,
        proposal,
      ),
    };
  }

  static final _proposalKind = ActionProposedByAgentLoop.kind;

  @override
  final EntryId id;

  /// The bytes [id] was worked out from.
  final Uint8List _stored;

  final TrajectoryOnRecord trajectory;

  final ActionProposedByAgentLoop _proposal;

  /// Where in its trajectory the loop proposed it.
  PlaceInTrajectory get place => _proposal.place;

  /// The action as the loop proposed it.
  Action<Object> get action => _proposal.action;

  /// The flight director's deny on this proposal when [decided], or
  /// anything the flight director does to decide it, throws. Its words are
  /// fixed, so what threw stays in the flight director's own log and never
  /// reaches the loop.
  FlightDirectorRefusalOfUndecidedEntry refusedAsDecidingFailed() =>
      FlightDirectorRefusalOfUndecidedEntry.decidingFailed(_stored);

  /// The one way to make a decision entry. Unless [agency] rules the
  /// trajectory's suit out, exactly one callback runs: the
  /// one for this proposal's kind, handed this proposal's action, or for a
  /// read the path, since a text read and a bytes read of one path reveal
  /// the same file and one rule decides both. It returns
  /// that kind's ruling, and this builds the allow or the deny from its own
  /// copy of the action and [trajectory]'s record, so no value a callback
  /// returns or keeps can become another proposal's allow.
  ///
  /// An allow that would change what [blocked] names is a [Deny] instead:
  /// [MayHaveRunBefore] for an action that stopped partway, which needs a
  /// person, and otherwise [WaitsOn] for one still in flight. A model
  /// call's driver is [modelDriverOf] its settings' sign-in, deployment
  /// data; one no model driver serves is denied with [GrantDoesNotFit],
  /// since the rules allowed what can't be sent. A post is drawn here, by
  /// the record's writer from this proposal's content, to the record's
  /// endpoint: a trajectory with no endpoint is refused, and one whose
  /// endpoint a driver sends to gets [NoDriverForPostEndpoint], since no
  /// driver sends it yet.
  ///
  /// [agency] is the flight director's own: a file or program allow goes to
  /// the driver user of the record's suit, and root's driver users are
  /// named for [agency]. A numbered suit of another agency is not this
  /// flight director's to decide for, so every proposal on it is denied.
  FlightDirectorDecisionOnAction decided({
    required Agency agency,
    required DateTime validUntil,
    required Blocked blocked,
    required ModelDriver? Function(ModelSignInName signIn) modelDriverOf,
    required ReadRuling Function(RelativePath path) onRead,
    required WriteRuling Function(WriteAction action) onWrite,
    required RunRuling Function(RunAction action) onRun,
    required WebRequestsRuling Function(MakeWebRequestsAction action)
    onWebRequests,
    required FetchRuling Function(FetchAction action) onFetch,
    required ModelCallRuling Function(AskTheModelAction action) onModelCall,
    required PostRuling Function(PostAction action) onPost,
  }) {
    final action = this.action;
    Deny deny(DenialReason reason, List<EntryId> reliedOn) =>
        Deny.of(action, reason, reliedOn);
    final drivers = _suitDrivers(trajectory.suit, agency);
    if (drivers == null) {
      return FlightDirectorDecisionOnAction.answering(
        _stored,
        trajectory: trajectory.id,
        place: place,
        decision: deny(
          const RefusedByRules('its suit is another agency\'s'),
          const [],
        ),
      );
    }
    final (file: fileDriver, program: programDriver) = drivers;
    final Decision ruled = switch (action) {
      ReadAction(:final path) => switch (onRead(path)) {
        Refuse(:final reason, :final reliedOn) => deny(reason, reliedOn),
        GrantRead(:final by, :final reliedOn) => AllowedRead.of(
          path,
          by: by,
          driver: fileDriver,
          validUntil: validUntil,
          reliedOn: reliedOn,
        ),
      },
      ReadBytesAction(:final path) => switch (onRead(path)) {
        Refuse(:final reason, :final reliedOn) => deny(reason, reliedOn),
        GrantRead(:final by, :final reliedOn) => AllowedReadBytes.of(
          path,
          by: by,
          driver: fileDriver,
          validUntil: validUntil,
          reliedOn: reliedOn,
        ),
      },
      WriteAction(:final file) => switch (onWrite(action)) {
        Refuse(:final reason, :final reliedOn) => deny(reason, reliedOn),
        GrantWrite(:final by, :final reliedOn) => AllowedWrite.of(
          file,
          by: by,
          driver: fileDriver,
          validUntil: validUntil,
          reliedOn: reliedOn,
        ),
      },
      RunAction(:final program, :final args) => switch (onRun(action)) {
        Refuse(:final reason, :final reliedOn) => deny(reason, reliedOn),
        GrantRun(:final by, :final programsIn, :final reliedOn) =>
          AllowedRun.of(
            program,
            args,
            programsIn: programsIn,
            by: by,
            driver: programDriver,
            validUntil: validUntil,
            reliedOn: reliedOn,
          ),
      },
      MakeWebRequestsAction(:final requests) => switch (onWebRequests(action)) {
        Refuse(:final reason, :final reliedOn) => deny(reason, reliedOn),
        GrantWebRequests(:final ruleFor, :final reliedOn) => switch ([
          for (final request in requests.requests)
            switch (ruleFor(request)) {
              (:final rule, :final keeps, :final by) => (
                request: request,
                rule: rule,
                keeps: keeps,
                by: by,
              ),
            },
        ]) {
          final asked
              when !asked.every((a) => a.keeps.pairsWith(a.request.keep)) =>
            deny(const KeepRuleDoesNotFit(), reliedOn),
          final asked => switch (GrantedWebRequests.of(asked)) {
            final granted? => AllowedWebRequests.of(
              granted,
              validUntil: validUntil,
              reliedOn: reliedOn,
            ),
            null => deny(const RedirectRuleDoesNotFit(), reliedOn),
          },
        },
      },
      FetchAction(:final fetch) => switch (onFetch(action)) {
        Refuse(:final reason, :final reliedOn) => deny(reason, reliedOn),
        GrantFetch(:final keeps, :final reliedOn)
            when !keeps.pairsWith(fetch.keep) =>
          deny(const KeepRuleDoesNotFit(), reliedOn),
        GrantFetch(:final rule, :final keeps, :final by, :final reliedOn) =>
          switch (GrantedFetch.of(fetch, rule, keeps, by)) {
            final granted? => AllowedFetch.of(
              granted,
              validUntil: validUntil,
              reliedOn: reliedOn,
            ),
            null => deny(const RedirectRuleDoesNotFit(), reliedOn),
          },
      },
      AskTheModelAction(requestEntry: final call) => switch (onModelCall(
        action,
      )) {
        Refuse(:final reason, :final reliedOn) => deny(reason, reliedOn),
        GrantModelCall(:final settings, :final entries, :final reliedOn) =>
          entries.trajectory != trajectory.id
              ? deny(ModelRequestEntryMissing(call.request), reliedOn)
              : switch (ModelRequestAsRead.of(call, entries.stored)) {
                  ModelRequestReadNotAsNamed(:final why) => deny(why, reliedOn),
                  final ModelRequestAsRead request => switch (modelDriverOf(
                    settings.settings.signIn,
                  )) {
                    final driver? => AllowedModelCall.of(
                      request,
                      settings,
                      driver: driver,
                      validUntil: validUntil,
                      reliedOn: reliedOn,
                    ),
                    null => deny(
                      NoModelDriverForSignIn(settings.settings.signIn),
                      reliedOn,
                    ),
                  },
                },
      },
      PostAction(:final content) => switch (trajectory.post) {
        null => deny(const RefusedByRules('no post endpoint'), const []),
        (UnderWebAddressWithWriter() ||
                PinnedBodyWithWriter() ||
                ThroughDriverEndpoint()) &&
            final post =>
          switch (onPost(action)) {
            Refuse(:final reason, :final reliedOn) => deny(reason, reliedOn),
            GrantPost(:final signIn, :final by, :final reliedOn) =>
              switch (_drawPost(post, trajectory.id, content, signIn)) {
                final granted? => AllowedPost.of(
                  granted,
                  by: by,
                  validUntil: validUntil,
                  reliedOn: reliedOn,
                ),
                null => deny(switch (post) {
                  ThroughDriverEndpoint() => const NoDriverForPostEndpoint(),
                  UnderWebAddressWithWriter() ||
                  PinnedBodyWithWriter() => const PostDoesNotFitEndpoint(),
                }, reliedOn),
              },
          },
      },
    };
    return FlightDirectorDecisionOnAction.answering(
      _stored,
      trajectory: trajectory.id,
      place: place,
      decision: _blockedOrAsRuled(ruled, blocked, deny),
    );
  }
}

/// [content] drawn by [post]'s writer, granted to go to its endpoint as
/// [signIn]; null when the writer throws, the endpoint's `of` refuses what
/// was drawn, or a driver sends to it, which none does yet.
GrantToPostAsWebRequests? _drawPost(
  PostEndpointWithWriter post,
  TrajectoryId trajectory,
  PostContent content,
  SignIn signIn,
) => switch (post) {
  UnderWebAddressWithWriter(:final to, :final writer) => switch (_drawnOrNull(
    () => (writer.draw(to, trajectory, content), writer.readingRule),
  )) {
    (final drawn, final rule)? => GrantToPostUnderWebAddress.of(
      to,
      asSignIn: signIn,
      drawn: drawn,
      readingRule: rule,
    ),
    null => null,
  },
  PinnedBodyWithWriter(:final to, :final writer) => switch (_drawnOrNull(
    () => (writer.draw(to, trajectory, content), writer.readingRule),
  )) {
    (final pieces, final rule)? => GrantToPostWithPinnedBody.of(
      to,
      asSignIn: signIn,
      pieces: pieces,
      readingRule: rule,
    ),
    null => null,
  },
  ThroughDriverEndpoint() => null,
};

/// The file and program drivers of [suit] for a flight director of
/// [agency]; null for a numbered suit of another agency.
({FileDriver file, ProgramDriver program})? _suitDrivers(
  Suit suit,
  Agency agency,
) => switch (suit) {
  final NumberedSuit numbered when numbered.agency == agency => (
    file: FileDriver(FileDriverUser.of(numbered)),
    program: ProgramDriver(ProgramDriverUser.of(numbered)),
  ),
  NumberedSuit() => null,
  OneUser() => (
    file: FileDriver(FileDriverUser.ofRoot(agency)),
    program: ProgramDriver(ProgramDriverUser.ofRoot(agency)),
  ),
};

/// What a module's post writer [draw]s, or null when it throws anything,
/// so the proposal is recorded as denied instead of the exception leaving
/// `decided` before any decision is recorded, to throw again on every
/// restart. Errors are caught too: a writer's bug, such as a [RangeError]
/// while cutting text to a service's limit, is the likeliest throw.
T? _drawnOrNull<T extends Object>(T Function() draw) {
  try {
    return draw();
  } on Object {
    return null;
  }
}

/// [ruled], or, when it allows a change [blocked] names, a [Deny]: a
/// partial run first, since it needs a person, then an allow in flight.
Decision _blockedOrAsRuled(
  Decision ruled,
  Blocked blocked,
  Deny Function(DenialReason reason, List<EntryId> reliedOn) deny,
) {
  if (ruled is Deny) return ruled;
  final changes = changesOf(ruled);
  // The entry's own target, so the deny describes the earlier action.
  WhatAnActionChanges? met(BlockingEntry entry) {
    for (final change in changes) {
      for (final target in entry.targets) {
        if (target.blocks(change)) return target;
      }
    }
    return null;
  }

  for (final entry in blocked) {
    if (entry case StoppedPartwayAt(:final outcome)) {
      if (met(entry) case final target?) {
        return deny(
          MayHaveRunBefore(target, previous: outcome),
          ruled.reliedOn,
        );
      }
    }
  }
  for (final entry in blocked) {
    if (entry case InFlight(:final allow)) {
      if (met(entry) case final target?) {
        return deny(WaitsOn(target, allow: allow), ruled.reliedOn);
      }
    }
  }
  return ruled;
}

/// The entries that block a change on a trajectory now, which the flight
/// director builds from the trajectory's chain and its own decisions: one
/// element per entry, so two on one target are two, and clearing one leaves
/// the other.
typedef Blocked = Set<BlockingEntry>;

/// An entry that blocks changing its [targets] on its trajectory.
sealed class BlockingEntry {
  const BlockingEntry();

  /// What it blocks.
  Set<WhatAnActionChanges> get targets;
}

/// The outcome written as [outcome] stopped partway, or a taken allow passed
/// its deadline with no outcome, and no person has cleared it since: it may
/// have changed [targets] already. A person's clear names [outcome].
final class StoppedPartwayAt extends BlockingEntry {
  StoppedPartwayAt(this.outcome, Set<WhatAnActionChanges> targets)
    : targets = Set.unmodifiable(targets);

  final EntryId outcome;

  @override
  final Set<WhatAnActionChanges> targets;

  @override
  bool operator ==(Object other) =>
      other is StoppedPartwayAt && other.outcome == outcome;

  @override
  int get hashCode => Object.hash(StoppedPartwayAt, outcome);
}

/// The allow written as [allow] has no outcome yet, untaken and unexpired
/// or taken within its deadline. It ends at its outcome, at the record that
/// ends it as expired, or by becoming a [StoppedPartwayAt]; no person
/// clears it.
final class InFlight extends BlockingEntry {
  InFlight(this.allow, Set<WhatAnActionChanges> targets)
    : targets = Set.unmodifiable(targets);

  final EntryId allow;

  @override
  final Set<WhatAnActionChanges> targets;

  @override
  bool operator ==(Object other) => other is InFlight && other.allow == allow;

  @override
  int get hashCode => Object.hash(InFlight, allow);
}

/// A read's ruling: [GrantRead] or [Refuse].
sealed class ReadRuling {
  List<EntryId> get reliedOn;
}

/// A write's ruling: [GrantWrite] or [Refuse].
sealed class WriteRuling {
  List<EntryId> get reliedOn;
}

/// A run's ruling: [GrantRun] or [Refuse].
sealed class RunRuling {
  List<EntryId> get reliedOn;
}

/// Web requests' ruling: [GrantWebRequests] or [Refuse].
sealed class WebRequestsRuling {
  List<EntryId> get reliedOn;
}

/// A fetch's ruling: [GrantFetch] or [Refuse].
sealed class FetchRuling {
  List<EntryId> get reliedOn;
}

/// A model call's ruling: [GrantModelCall] or [Refuse].
sealed class ModelCallRuling {
  List<EntryId> get reliedOn;
}

/// A post's ruling: [GrantPost] or [Refuse].
sealed class PostRuling {
  List<EntryId> get reliedOn;
}

/// A post allowed by the row [by], to go as [signIn], the sign-in that row
/// lets a post to the trajectory's endpoint go as.
final class GrantPost implements PostRuling {
  const GrantPost({
    required this.signIn,
    required this.by,
    this.reliedOn = const [],
  });

  final SignIn signIn;
  final AllowedByRow by;

  @override
  final List<EntryId> reliedOn;
}

/// Refused, because of [reason], having read [reliedOn]: a ruling of every
/// kind.
final class Refuse
    implements
        ReadRuling,
        WriteRuling,
        RunRuling,
        WebRequestsRuling,
        FetchRuling,
        ModelCallRuling,
        PostRuling {
  const Refuse(this.reason, {this.reliedOn = const []});

  final DenialReason reason;

  @override
  final List<EntryId> reliedOn;
}

/// A read allowed by [by]; null when no rule governs it.
final class GrantRead implements ReadRuling {
  const GrantRead({required this.by, this.reliedOn = const []});

  final AllowedByRowOrPerson? by;

  @override
  final List<EntryId> reliedOn;
}

/// A write allowed by [by]; null when no rule governs it.
final class GrantWrite implements WriteRuling {
  const GrantWrite({required this.by, this.reliedOn = const []});

  final AllowedByRowOrPerson? by;

  @override
  final List<EntryId> reliedOn;
}

/// A run allowed by [by], starting the proposal's program from
/// [programsIn].
final class GrantRun implements RunRuling {
  const GrantRun({
    required this.by,
    required this.programsIn,
    this.reliedOn = const [],
  });

  final AllowedRunBy by;

  /// The folder the run's program is started from: the file run is this
  /// folder and the proposal's program name, whatever a PATH search would
  /// find for that name.
  final ProgramsFolder programsIn;

  @override
  final List<EntryId> reliedOn;
}

/// Web requests allowed, each request given its redirect rule, what of its
/// response body it keeps, and the row or person that granted them, by
/// [ruleFor].
final class GrantWebRequests implements WebRequestsRuling {
  const GrantWebRequests({required this.ruleFor, this.reliedOn = const []});

  final ({RedirectRule rule, ResponseBodyRule keeps, AllowedByRowOrPerson by})
  Function(ProposedRequest request)
  ruleFor;

  @override
  final List<EntryId> reliedOn;
}

/// A fetch allowed by [by], following [rule] and keeping what [keeps] lets
/// through of its body.
final class GrantFetch implements FetchRuling {
  const GrantFetch({
    required this.rule,
    required this.keeps,
    required this.by,
    this.reliedOn = const [],
  });

  final RedirectRule rule;
  final ResponseBodyRule keeps;
  final AllowedByRowOrPerson by;

  @override
  final List<EntryId> reliedOn;
}

/// A model call allowed to go out as [settings], which say what let it
/// through, with [entries], what the flight director read for it. Deciding
/// checks them against the call with [ModelRequestAsRead.of]; a call whose
/// entries were read from another trajectory, or are not as named, is
/// denied with the [ModelRequestNotAsNamed] that gives.
final class GrantModelCall implements ModelCallRuling {
  const GrantModelCall(
    this.settings, {
    required this.entries,
    this.reliedOn = const [],
  });

  final CallSettingsGranted settings;

  /// The request entry and its pieces, with the trajectory whose chain
  /// they were read from.
  final EntriesReadFromTrajectory entries;

  @override
  final List<EntryId> reliedOn;
}

/// Logbook entries as the logbook stores them (`<kind>`, `<previous>`, then
/// the body), each read from the chain of [trajectory]. Deciding a model
/// call takes its entries only from the call's own trajectory, so an entry
/// another trajectory holds is never sent with it.
final class EntriesReadFromTrajectory {
  EntriesReadFromTrajectory(this.trajectory, Iterable<Uint8List> stored)
    : stored = List.unmodifiable(stored);

  /// The trajectory whose chain [stored] was read from.
  final TrajectoryId trajectory;

  final List<Uint8List> stored;
}
