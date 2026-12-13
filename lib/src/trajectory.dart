/// One agent's own trajectory, and what decides and carries out its
/// actions: moved here from `is_airlock_api` (0.21.0, "the contract holds
/// types and their JSON only"), since deciding and carrying an action out
/// is this package's job, never the contract's.
library;

import 'dart:async';

import 'package:checked_json/checked_json.dart' show JsonObject;
import 'package:is_airlock_api/is_airlock_api.dart';
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart';
import 'package:is_file_request_vocabulary/is_file_request_vocabulary.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart'
    show AsksTheModel, ModelAndSignIn, ModelReply, ReplyArriving;
import 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
import 'package:is_pool_user_vocabulary/is_pool_user_vocabulary.dart' show Suit;
import 'package:is_program_request_vocabulary/is_program_request_vocabulary.dart';
import 'package:is_relative_path_vocabulary/is_relative_path_vocabulary.dart';
import 'package:is_shapes/is_shapes.dart' show EntryId, TrajectoryId;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart'
    show Origin, WebPath;
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';

import 'allow_expiry.dart';

/// Writes what the airlock decided about an action, and what became of it,
/// to the logbook. Deciding itself is `is_airlock_api`'s own
/// [ProposalToDecide.decided], called once per proposal before a
/// [Trajectory] is ever reached — a [Trajectory] only carries out what it
/// is handed.
abstract interface class DecidesActionsAndWritesToTheLogbook {
  /// Keeps [decision] in the logbook, returning null. An action's driver
  /// is reached only once its decision is kept.
  ///
  /// Returns why not instead when the logbook will never keep this
  /// decision. Any other error thrown here ends the call.
  Future<DecisionNotKept?> writeDecision(AirlockDecisionOnAction decision);

  /// Keeps in the logbook what the action [decision] was about came to:
  /// [result], what it ran to or why it was refused, which [resultAsJson]
  /// holds as its program's codec writes it. The action's continuation sees
  /// [result] only once it is kept; an error thrown here ends the call.
  /// Returns false when another outcome answers the proposal instead.
  Future<bool> writeResult(
    AirlockDecisionOnAction decision,
    Outcome<Object> result, {
    required Object? resultAsJson,
  });

  /// Keeps [decision]'s grant to the file driver for [suit]: a new
  /// [fileRequestGrantedKind] entry extending its chain, naming [request]
  /// (as `is_file_request_vocabulary`'s own [FileRequest.toJson] writes it)
  /// and [suit], so the driver serving it can filter on that one field. An
  /// allowed
  /// read or write takes this path instead of [writeResult]'s: the grant
  /// names no result, since the file driver carries the request out and
  /// writes the real outcome itself (file_driver's own design,
  /// "file-grants-through-the-logbook"). An error thrown here ends the
  /// call, same as [writeDecision].
  Future<void> writeFileGrant(
    AirlockDecisionOnAction decision,
    Suit suit,
    FileRequest request,
  );

  /// The kind and body of [entry], when it belongs to [trajectory]: the
  /// body as text, after its `<kind>\n<previous>\n` header. Or [NothingRan]
  /// with why not. Whoever reads it checks the kind it expects, since a
  /// loop may write a body of any shape under its own kinds.
  Future<Outcome<({String kind, String body})>> entryOn(
    TrajectoryId trajectory,
    EntryId entry,
  );
}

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

/// The kind of the logbook entry [DecidesActionsAndWritesToTheLogbook.writeFileGrant]
/// writes: an allowed file action, granted to the file driver but not yet
/// carried out. Only `suit-N`'s own driver answers it, by subscribing to
/// the logbook itself (file_driver's own design,
/// "file-grants-through-the-logbook") — there is no socket into it.
const fileRequestGrantedKind = 'file-request-granted';

/// [proposed], [suit] and [request] as [fileRequestGrantedKind]'s body.
/// Names no trajectory: the grant extends the decision's own fresh chain,
/// which no trajectory owns (a trajectory's chain takes entries only from
/// its loop user, so the decision cannot attach), and `Entry.trajectory`
/// is therefore null for it. [suit] is the proposal's own trajectory's
/// suit, so a driver filters on that one field and never follows a grant
/// back to its trajectory.
Object? fileRequestGrantedToJson(
  EntryId proposed,
  Suit suit,
  FileRequest request,
) => {'proposed': proposed.hex, 'suit': suit.name, 'request': request.toJson()};

/// One agent's own trajectory: the line its actions are proposed on.
///
/// Its drivers are those it was given, acting for the path, each wherever
/// it runs. They are reached only by a decision already made for this
/// trajectory's own crux — deciding is `is_airlock_api`'s own
/// [ProposalToDecide.decided], called before [consider] is ever reached, so
/// every allow this carries out already names exactly what runs.
///
/// [webAddressReplies] and [pinnedBodyReplies] are the modules' writers
/// that [consider] reads back the response id of an already-drawn reply
/// with, for each kind of reply endpoint; a reply to an endpoint this
/// trajectory has no writer for runs nothing.
///
/// [suitIsServing] is the airlock service's own live state (which suits a
/// `file-driver-serving` entry names, not yet matched by a
/// `file-driver-stopped`), reached for at every file action's decide
/// time rather than assumed: a grant with no driver to answer it would
/// leave the loop waiting forever, same stall as
/// https://github.com/intersyntactic/airlock/issues/65.
final class Trajectory {
  Trajectory({
    required this.id,
    required this._drivers,
    required this._airlock,
    required this.suit,
    required this._suitIsServing,
    this._webAddressReplies,
    this._pinnedBodyReplies,
    this._now = DateTime.now,
  });

  /// Reads the time an allow's `validUntil` is checked against.
  final DateTime Function() _now;

  final WritesReplyRequests<RepliesUnderWebAddress>? _webAddressReplies;
  final PinnedBodyReplyWriters? _pinnedBodyReplies;
  final bool Function(Suit suit) _suitIsServing;

  /// Names this trajectory in every entry written for it.
  final TrajectoryId id;

  /// The OS user this path's programs and file actions run as. One per
  /// path, kept for the path's life.
  final Suit suit;

  final DecidesActionsAndWritesToTheLogbook _airlock;
  final Drivers _drivers;
  final _decisions = StreamController<AirlockDecisionOnAction>.broadcast(
    sync: true,
  );
  final _results =
      StreamController<
        ({AirlockDecisionOnAction decision, Outcome<Object> result})
      >.broadcast(sync: true);
  final _underway = StreamController<Underway>.broadcast(sync: true);

  /// Each decision once the logbook has kept it.
  Stream<AirlockDecisionOnAction> get decisions => _decisions.stream;

  /// Each action's result, or why it was refused, once the logbook has kept
  /// it, with the decision it follows. An allowed read or write with a
  /// serving driver never appears here: its decision is granted to the
  /// file driver instead, and [decisions] is the only stream that sees it.
  /// One with no driver serving its suit appears here as [NothingRan], the
  /// same as a [Deny].
  Stream<({AirlockDecisionOnAction decision, Outcome<Object> result})>
  get results => _results.stream;

  /// What drivers report while actions are underway: for a live view, and
  /// never written to the logbook.
  Stream<Underway> get underway => _underway.stream;

  /// [decided] — already decided, by `is_airlock_api`'s own
  /// [ProposalToDecide.decided] — written to the logbook, and, if it
  /// allows an action, carried out by this trajectory's drivers. Its
  /// decision and its result both name [decided]'s own [proposed] entry.
  /// The one way an action reaches this trajectory's drivers.
  ///
  /// Returns null, or why the logbook will never keep a decision on this
  /// proposal; then nothing runs and nothing more is written.
  Future<DecisionNotKept?> consider(AirlockDecisionOnAction decided) async {
    if (await _airlock.writeDecision(decided) case final refused?) {
      return refused;
    }
    _decisions.add(decided);
    final decision = decided.decision;
    // A decision write retries through a logbook outage, so an allow can
    // be kept after its own validUntil: nothing may act on it then.
    if (decision case final Allow<Object> allow
        when allow.hasExpiredAt(_now())) {
      await _written(
        decided,
        const NothingRan('its allow expired before the logbook kept it'),
      );
      return null;
    }
    final fileRequest = _fileRequestFor(decision);
    if (fileRequest != null) {
      if (_suitIsServing(suit)) {
        // A file action takes its own path, not carriedOutBy's: the
        // file driver runs as the suit's own user, reached only
        // through the logbook, so this writes the grant and returns,
        // with no result of its own (file_driver's own design,
        // "file-grants-through-the-logbook").
        await _airlock.writeFileGrant(decided, suit, fileRequest);
        return null;
      }
      // No driver is serving this suit — granting would leave the loop
      // waiting forever, the stall in airlock issue #65. Answered the
      // same way a Deny would be, through the ordinary result path
      // below, rather than through a grant nothing will ever take.
      await _written(decided, NothingRan('no file driver is serving $suit'));
      return null;
    }
    final Outcome<Object> result;
    try {
      result = switch (decision) {
        Deny(:final why) => NothingRan(why),
        final Allow<Object> allowed =>
          await allowed.carryOut(
                _ProgramsFor(
                  this,
                  (progress) =>
                      _underway.add(Underway(id, decided.place, progress)),
                ),
              ) ??
              const NothingRan('this machine cannot run it'),
      };
    } catch (thrown) {
      // A driver that throws may have reached the world first, so its
      // result says what it did is unknown, and the throw still ends the
      // call.
      await _written(
        decided,
        StoppedPartway<Object>(why: 'the driver threw: $thrown', done: null),
      );
      rethrow;
    }
    await _written(decided, result);
    return null;
  }

  Future<void> _written(
    AirlockDecisionOnAction decided,
    Outcome<Object> result,
  ) async {
    final resultAsJson = switch (decided.decision) {
      final Allow<Object> allowed => allowed.outcomeToJson(result),
      Deny() => result.toJson((_) => null),
    };
    if (await _airlock.writeResult(
      decided,
      result,
      resultAsJson: resultAsJson,
    )) {
      _results.add((decision: decided, result: result));
    }
  }
}

/// What a driver reported, [progress], while the allow at [place] on the
/// trajectory named [trajectoryId] was underway.
final class Underway {
  const Underway(this.trajectoryId, this.place, this.progress);

  final TrajectoryId trajectoryId;
  final PlaceInTrajectory place;
  final DriverProgress progress;
}

/// What a driver reported while an action was underway: a program's
/// [Printed] line, or a model's [ReplyArriving] piece.
sealed class DriverProgress {
  const DriverProgress();
}

final class ProgramPrinted extends DriverProgress {
  const ProgramPrinted(this.printed);

  final Printed printed;
}

final class ModelReplyArriving extends DriverProgress {
  const ModelReplyArriving(this.piece);

  final ReplyArriving piece;
}

/// The drivers that carry out a trajectory's actions, one named slot per
/// kind: at most one driver of each, so two of one kind can never be given
/// together.
typedef Drivers = ({
  ReadsAndWritesFiles? files,
  RunsPrograms? programs,
  CarriesOutWebRequests? web,
  AsksTheModel? model,
});

/// [CarriesOutEachProgram] for one decided action on [_trajectory]: built
/// fresh per [Trajectory.consider] call. Every method is handed exactly
/// what runs — a [GrantedRequest], a [CallSettingsGranted], a
/// [GrantedReply] — by the [Allow] case that calls it, already bound to
/// its redirect rule or endpoint at decide time, so nothing here re-checks
/// or rebinds a grant; it only dispatches to the matching driver.
final class _ProgramsFor implements CarriesOutEachProgram {
  const _ProgramsFor(this._trajectory, this._report);

  final Trajectory _trajectory;
  final void Function(DriverProgress progress) _report;

  @override
  Future<Outcome<ReadResult>>? readFile(RelativePath path) =>
      _trajectory._drivers.files?.read(path);

  @override
  Future<Outcome<BytesReadResult>>? readFileBytes(RelativePath path) =>
      _trajectory._drivers.files?.readBytes(path);

  @override
  Future<Outcome<Wrote>>? writeFile(FileText file) =>
      _trajectory._drivers.files?.write(file);

  @override
  Future<Outcome<ExecResult>>? runExecutable(ProgramName program, Args args) =>
      _trajectory._drivers.programs?.runProgram(
        program,
        args,
        report: (printed) => _report(ProgramPrinted(printed)),
      );

  @override
  Future<Outcome<List<WebResponse>>>? makeWebRequests(
    List<GrantedRequest> requests,
  ) => switch (_trajectory._drivers.web) {
    null => null,
    final web => _send(web, requests),
  };

  @override
  Future<Outcome<WebResponse>>? fetchFromWeb(GrantedRequest fetch) =>
      _trajectory._drivers.web?.carryOutWebRequest(fetch);

  @override
  Future<Outcome<ModelReply>>? askTheModel(
    ModelRequestEntryId call,
    CallSettingsGranted granted,
  ) => switch (_trajectory._drivers.model) {
    null => null,
    final driver => _ask(driver, _trajectory, call, granted.settings, _report),
  };

  @override
  Future<Outcome<List<PostedMessage>>>? replyToOwnConversation(
    GrantedReply granted,
  ) => switch (granted) {
    GrantedReplyUnderWebAddress(to: final to, requests: final requests) =>
      switch (_trajectory._drivers.web) {
        null => null,
        final web => switch (_trajectory._webAddressReplies) {
          null => null,
          final writer => _sendReply(
            web,
            requests,
            writer.posted,
            (id) => PostedUnderWebAddress.answering(to, id),
          ),
        },
      },
    GrantedReplyWithPinnedBody(to: final to, requests: final requests) =>
      switch (_trajectory._drivers.web) {
        null => null,
        final web => switch (_trajectory._pinnedBodyReplies?.writerFor(to)) {
          null => null,
          final writer => _sendReply(
            web,
            requests,
            writer.posted,
            (id) => PostedWithPinnedBodyFields.answering(to, id),
          ),
        },
      },
    // No driver carries out a reply sent through a driver yet: airlock has
    // no driver for RepliesThroughDriverToAddress's Drivers slot today.
    GrantedReplyThroughDriver() => null,
  };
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

/// Asks [driver] the model [call] names, through [trajectory]'s own chain:
/// reads the [ModelRequestFromPieces] and each of its pieces, joins each
/// text, and hands the driver exactly those texts, as the sign-in and
/// model [settings] grants — the proposal names neither, so a call never
/// goes out as anything but what the airlock allowed. Any piece missing, on
/// another chain, or not joining to its hash refuses the call before the
/// driver is reached.
Future<Outcome<ModelReply>> _ask(
  AsksTheModel driver,
  Trajectory trajectory,
  ModelRequestEntryId call,
  ModelAndSignIn settings,
  void Function(DriverProgress progress) report,
) async {
  final ModelRequestFromPieces request;
  switch (await _bodyOf(
    trajectory,
    call.request,
    ModelRequestFromPieces.kind,
  )) {
    case NothingRan(:final why) || StoppedPartway(:final why):
      return NothingRan(why);
    case Ran(output: final text):
      try {
        request = ModelRequestFromPieces.fromJson(JsonObject.decode(text));
      } on FormatException catch (e) {
        return NothingRan('not a model request: ${e.message}');
      }
  }
  Future<Outcome<String>> joined(TextFromPieces text) async {
    final texts = <String>[];
    for (final piece in text.pieces) {
      switch (await _bodyOf(trajectory, piece, ModelRequestPiece.kind)) {
        case NothingRan(:final why) || StoppedPartway(:final why):
          return NothingRan(why);
        case Ran(output: final text):
          try {
            texts.add(ModelRequestPiece.fromJson(JsonObject.decode(text)).text);
          } on FormatException catch (e) {
            return NothingRan('not a model request piece: ${e.message}');
          }
      }
    }
    return text.join(texts);
  }

  final systemPrompt = await joined(request.systemPrompt);
  final asked = await joined(request.request);
  return switch ((systemPrompt, asked)) {
    (NothingRan(:final why) || StoppedPartway(:final why), _) ||
    (
      _,
      NothingRan(:final why) || StoppedPartway(:final why),
    ) => NothingRan(why),
    (Ran(output: final system), Ran(output: final text)) =>
      await driver.askTheModel(
        settings.signIn,
        settings.model,
        system,
        text,
        report: (piece) => report(ModelReplyArriving(piece)),
      ),
  };
}

/// [decision] as the request a file grant names, when it is an allowed
/// read or write; null for every other decision, which takes the ordinary
/// [Allow.carryOut] path instead.
FileRequest? _fileRequestFor(Decision decision) => switch (decision) {
  AllowedRead(:final path) => ReadFileRequest(path),
  AllowedReadBytes(:final path) => ReadFileBytesRequest(path),
  AllowedWrite(:final file) => WriteFileRequest(file),
  Deny() ||
  AllowedStart() ||
  AllowedWebRequests() ||
  AllowedFetch() ||
  AllowedModelCall() ||
  AllowedReply() => null,
};

/// The body of [entry], which must belong to [trajectory] and be of [kind],
/// as [DecidesActionsAndWritesToTheLogbook.entryOn] reads it; or
/// [NothingRan] with why not, since a read leaves the world as it was. The
/// kind is checked, since a loop may write a body of any shape under its
/// own kinds on its own chain.
Future<Outcome<String>> _bodyOf(
  Trajectory trajectory,
  EntryId entry,
  String kind,
) async => switch (await trajectory._airlock.entryOn(trajectory.id, entry)) {
  NothingRan(:final why) || StoppedPartway(:final why) => NothingRan(why),
  Ran(output: (kind: final kept, :final body)) when kept == kind => Ran(body),
  Ran(output: (kind: final kept, body: _)) => NothingRan(
    'entry $entry is a $kept, not a $kind',
  ),
};

/// Sends [requests], already drawn and granted for a reply, in order, and
/// reads what each posted with [posted], each id made a [PostedMessage] by
/// [answer].
///
/// Every request was already checked against its endpoint and bound to its
/// sign-in when the reply was decided (`is_airlock_api`'s own
/// [GrantedReplyUnderWebAddress.of] / [GrantedReplyWithPinnedBody.of]), so
/// nothing here re-validates an address, a body or a sign-in. It stops at
/// the first request that did not post: [NothingRan] when that was the
/// first and the server said nothing posted; otherwise [StoppedPartway],
/// with `done` the messages that posted, and its `why` naming a message
/// whose fate is unknown.
Future<Outcome<List<PostedMessage>>> _sendReply<Id extends Object>(
  CarriesOutWebRequests web,
  List<GrantedRequest> requests,
  Outcome<Id> Function(WebResponse response) posted,
  PostedMessage Function(Id id) answer,
) async {
  if (requests.isEmpty) return const NothingRan('the reply drew no requests');
  final done = <PostedMessage>[];
  for (final request in requests) {
    final at = 'message ${done.length + 1} of ${requests.length}';
    final Outcome<Id> read = switch (await web.carryOutWebRequest(request)) {
      Ran(output: final response) => posted(response),
      final NothingRan nothing => nothing,
      StoppedPartway(:final why) => StoppedPartway(why: why, done: null),
    };
    switch (read) {
      case Ran(output: final id):
        done.add(answer(id));
      case NothingRan(:final why) when done.isEmpty:
        return NothingRan('$at: $why');
      case NothingRan(:final why):
        return StoppedPartway(why: '$at did not post: $why', done: done);
      case StoppedPartway(:final why):
        return StoppedPartway(
          why: '$at may have posted, unknown: $why',
          done: done,
        );
    }
  }
  return Ran(done);
}

/// Sends [requests] to [web], exactly these, in order, stopping at the
/// first that fails without retrying.
Future<Outcome<List<WebResponse>>> _send(
  CarriesOutWebRequests web,
  List<GrantedRequest> requests,
) async {
  final responses = <WebResponse>[];
  for (final request in requests) {
    final at = 'request ${responses.length + 1} of ${requests.length}';
    switch (await web.carryOutWebRequest(request)) {
      case NothingRan(:final why) when responses.isEmpty:
        return NothingRan('$at: $why');
      case NothingRan(:final why):
        return StoppedPartway(why: '$at: $why', done: responses);
      case StoppedPartway(:final why, done: null):
        return StoppedPartway(
          why: '$at went out with no response: $why',
          done: responses,
        );
      case StoppedPartway(:final why, done: final WebResponse response):
        return StoppedPartway(why: '$at: $why', done: [...responses, response]);
      case Ran(output: final SuccessfulResponse response):
        responses.add(response);
      case Ran(output: final response):
        return StoppedPartway(
          why: '$at: ${_responseRefusal(response)}',
          done: [...responses, response],
        );
    }
  }
  return Ran(responses);
}

/// Why [response] — never a [SuccessfulResponse], checked before this is
/// called — stopped the send: its status, and the site's own words for why
/// when it gave any, or which redirect the driver declined to follow.
String _responseRefusal(WebResponse response) => switch (response) {
  SuccessfulResponse() => '${response.status}',
  UnsuccessfulResponse(:final status, :final refusedBecause) =>
    refusedBecause == null ? '$status' : '$status $refusedBecause',
  RedirectNotFollowedResponse(:final status, :final notFollowed) =>
    '$status redirect not followed ($notFollowed)',
};
