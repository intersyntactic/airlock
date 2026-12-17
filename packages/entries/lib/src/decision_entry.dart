part of 'entries.dart';

/// What the flight director keeps as a
/// [FlightDirectorDecisionOnAction.kind] logbook entry: a decision on a
/// proposal it read and ruled on, or its refusal of an entry it did not
/// decide. The logbook accepts either as the one decision on that entry,
/// and the outcome answering the entry extends it.
sealed class FlightDirectorDecisionEntry {
  const FlightDirectorDecisionEntry();

  /// This entry's body, as the logbook keeps it.
  Uint8List toEntryBody();

  /// One line for a log.
  String describe();

  /// [body] read back whole, as the flight director reads its own history:
  /// a decision of any kind, to any driver, or a refusal. Not for a driver,
  /// which reads with [FlightDirectorDecisionOnAction.readForDriver].
  /// Throws a [FormatException] naming the part.
  static FlightDirectorDecisionEntry readFromHistory(
    Uint8List body, [
    String field = 'decided',
  ]) => _readEntry(_decisionBody(body, field), field);
}

/// The id the logbook names [stored] by: [ObjectId.of] its bytes, header and
/// body together.
EntryId _idOfStored(Uint8List stored) =>
    EntryId.parse(ObjectId.of(stored).hex)!; // same digest

/// [body] as is_logbook_vocabulary reads a decision: its head, then the
/// bytes after it.
DecisionBody _decisionBody(Uint8List body, String field) =>
    DecisionBody.parse(body) ??
    (throw FormatException('$field: not a decision entry body'));

/// [parsed] read as [FlightDirectorDecisionEntry.toEntryBody] wrote it: the
/// head only is_logbook_vocabulary reads, then one line of JSON. A
/// refusal's line holds `undecided` alone, and only under a deny head.
FlightDirectorDecisionEntry _readEntry(DecisionBody parsed, String field) {
  final json = _oneJsonLine(parsed.rest, field);
  final entry = EntryId.parse(parsed.proposal.hex)!; // same digest
  if (!json.has('undecided')) {
    return FlightDirectorDecisionOnAction._fromLine(
      json,
      parsed.head,
      entry,
      field,
    );
  }
  return _at(field, () {
    _exactly(field, json, const {'undecided'});
    if (parsed.head is! DenyHead) {
      throw FormatException('$field: a refusal under an allow head');
    }
    return FlightDirectorRefusalOfUndecidedEntry._(
      entry,
      _whyNotDecidedFromJson(json.raw('undecided'), '$field.undecided'),
    );
  });
}

/// The flight director's deny on the logbook entry [entry], which it did
/// not decide by the rules, because [why]. A deny dispatches nothing, so
/// the logbook accepts it on any entry, on a chain or none; the outcome
/// answering [entry], [outcomeToJson], extends it, so the loop that wrote
/// [entry] is answered.
///
/// Made only from the stored bytes the flight director read, by
/// [notAProposal], [decidingFailed] or [onTrajectoryNeverDecided], so
/// [entry] is always the id of an entry the flight director holds. Read
/// back by [FlightDirectorDecisionEntry.readFromHistory].
final class FlightDirectorRefusalOfUndecidedEntry
    extends FlightDirectorDecisionEntry {
  const FlightDirectorRefusalOfUndecidedEntry._(this.entry, this.why);

  /// [storedRequest], the bytes the logbook stored (`<kind>`, `<previous>`,
  /// then the body), refused because it is not a proposal: [why] names
  /// where the bad value was and what was wanted, never the value.
  static FlightDirectorRefusalOfUndecidedEntry notAProposal(
    Uint8List storedRequest,
    String why,
  ) => FlightDirectorRefusalOfUndecidedEntry._(
    _idOfStored(storedRequest),
    NotAProposal._(why),
  );

  /// [storedProposal], read as a proposal, refused because deciding it
  /// threw. Its words are fixed, so what threw stays in the flight
  /// director's own log and never reaches the loop.
  static FlightDirectorRefusalOfUndecidedEntry decidingFailed(
    Uint8List storedProposal,
  ) => FlightDirectorRefusalOfUndecidedEntry._(
    _idOfStored(storedProposal),
    const DecidingFailed._(),
  );

  /// [storedRequest], the bytes the logbook stored for an entry on a
  /// trajectory the flight director will never decide, refused because
  /// [because].
  static FlightDirectorRefusalOfUndecidedEntry onTrajectoryNeverDecided(
    Uint8List storedRequest,
    TrajectoryNeverDecided because,
  ) => FlightDirectorRefusalOfUndecidedEntry._(
    _idOfStored(storedRequest),
    OnTrajectoryNeverDecided._(because),
  );

  /// The logbook entry refused.
  final EntryId entry;

  final WhyNotDecided why;

  /// The deny head, [entry] as its parent line, then one line of JSON
  /// holding only `undecided`: [why].
  @override
  Uint8List toEntryBody() => DecisionBody(
    ObjectId.parse(entry.hex)!, // same digest
    DenyHead.deny,
    _jsonLine(JsonObject.of({'undecided': _whyNotDecidedToJson(why)})),
  ).encode();

  /// The body of the outcome-of-proposed-action entry that extends this
  /// refusal: [entry] answered with [NothingRan] and [why]'s words.
  Object? outcomeToJson() => outcomeOfProposedActionToJson(
    entry,
    NothingRan(why.why).toJson((_) => null),
  );

  @override
  String describe() => 'deny ${entry.hex} undecided: ${why.why}';

  @override
  bool operator ==(Object other) =>
      other is FlightDirectorRefusalOfUndecidedEntry &&
      other.entry == entry &&
      other.why == why;

  @override
  int get hashCode => Object.hash(entry, why);
}

/// Why the flight director refused an entry without deciding it.
sealed class WhyNotDecided {
  const WhyNotDecided();

  /// Why, in words, for the model.
  String get why;
}

/// The entry did not read as a proposal, because [why]: words that name
/// where the bad value was and what was wanted, never the value.
final class NotAProposal extends WhyNotDecided {
  const NotAProposal._(this.why);

  @override
  final String why;

  @override
  bool operator ==(Object other) => other is NotAProposal && other.why == why;

  @override
  int get hashCode => why.hashCode;
}

/// The proposal read, but deciding it failed. The words are fixed: what
/// failed may quote model-written text, so it goes only to the flight
/// director's own log.
final class DecidingFailed extends WhyNotDecided {
  const DecidingFailed._();

  @override
  String get why => 'the flight director failed while deciding it';
}

/// The entry is on a trajectory the flight director will never decide,
/// because [because].
final class OnTrajectoryNeverDecided extends WhyNotDecided {
  const OnTrajectoryNeverDecided._(this.because);

  final TrajectoryNeverDecided because;

  @override
  String get why => because.why;

  @override
  bool operator ==(Object other) =>
      other is OnTrajectoryNeverDecided && other.because == because;

  @override
  int get hashCode => because.hashCode;
}

/// Why a trajectory will never have rules and a suit to decide by.
enum TrajectoryNeverDecided {
  /// The entry that admitted it could not be read.
  admissionUnreadable("its trajectory's admission could not be read"),

  /// It closed before it had rules and a suit.
  closedBeforeRulesAndSuit(
    'its trajectory closed before it had rules and a suit',
  );

  const TrajectoryNeverDecided(this.why);

  /// Why, in words, for the model.
  final String why;
}

Object? _whyNotDecidedToJson(WhyNotDecided why) => switch (why) {
  NotAProposal(:final why) => {
    _NotDecidedCase.notAProposal.name: {'why': why},
  },
  DecidingFailed() => _NotDecidedCase.decidingFailed.name,
  OnTrajectoryNeverDecided(
    because: TrajectoryNeverDecided.admissionUnreadable,
  ) =>
    _NotDecidedCase.admissionUnreadable.name,
  OnTrajectoryNeverDecided(
    because: TrajectoryNeverDecided.closedBeforeRulesAndSuit,
  ) =>
    _NotDecidedCase.closedBeforeRulesAndSuit.name,
};

WhyNotDecided _whyNotDecidedFromJson(
  Object? raw,
  String field,
) => switch (_soleCase(raw, field, _NotDecidedCase.values)) {
  (_NotDecidedCase.notAProposal, final value) => _at('$field.notAProposal', () {
    final at = '$field.notAProposal';
    final json = _object(at, value);
    _exactly(at, json, const {'why'});
    return NotAProposal._(json.string('why'));
  }),
  (_NotDecidedCase.decidingFailed, _) => const DecidingFailed._(),
  (_NotDecidedCase.admissionUnreadable, _) => const OnTrajectoryNeverDecided._(
    TrajectoryNeverDecided.admissionUnreadable,
  ),
  (_NotDecidedCase.closedBeforeRulesAndSuit, _) =>
    const OnTrajectoryNeverDecided._(
      TrajectoryNeverDecided.closedBeforeRulesAndSuit,
    ),
};

/// The cases [_whyNotDecidedFromJson] reads.
enum _NotDecidedCase implements _WireCase {
  notAProposal(),
  decidingFailed(bare: true),
  admissionUnreadable(bare: true),
  closedBeforeRulesAndSuit(bare: true);

  const _NotDecidedCase({this.bare = false});

  @override
  final bool bare;
}

/// What the flight director decided about the proposal written as
/// [proposed], on the trajectory named [trajectoryId], at [place] in a
/// step, before any driver is reached. A driver carries out exactly what it
/// says: it is the dispatch source. With no outcome written after it, the
/// logbook shows the action was cut short.
///
/// Made by [answering] from the stored proposal, or read back by
/// [FlightDirectorDecisionEntry.readFromHistory] or [readForDriver].
final class FlightDirectorDecisionOnAction extends FlightDirectorDecisionEntry {
  const FlightDirectorDecisionOnAction._(
    this.trajectoryId,
    this.place,
    this.decision, {
    required this.proposed,
  });

  /// [decision] on [storedProposal], the bytes the logbook stored for the
  /// proposal (`<kind>`, `<previous>`, then the body), on [trajectory] at
  /// [place]. [proposed] is worked out from those bytes, never passed in.
  static FlightDirectorDecisionOnAction answering(
    Uint8List storedProposal, {
    required TrajectoryId trajectory,
    required PlaceInTrajectory place,
    required Decision decision,
  }) => FlightDirectorDecisionOnAction._(
    trajectory,
    place,
    decision,
    proposed: _idOfStored(storedProposal),
  );

  /// The kind of the logbook entry the flight director keeps it as.
  static final SenderWritableKind kind = Kind.flightDirectorDecisionOnAction;

  final TrajectoryId trajectoryId;
  final PlaceInTrajectory place;
  final Decision decision;

  /// The [ActionProposedByAgentLoop] logbook entry that asked for the
  /// action.
  final EntryId proposed;

  /// This decision as the body of its logbook entry:
  ///
  /// - the [DecisionBody] the logbook reads: [proposed] as the parent line,
  ///   then, for an [Allow], its driver and valid-until lines and a `reads`
  ///   line for each of its [Allow.reads], then an empty line ending the
  ///   head, written only by is_logbook_vocabulary. The head alone says
  ///   allow or deny;
  /// - one line of JSON: the trajectory, the place, and the decision. An
  ///   allow is one object whose one key names its case, holding exactly
  ///   what runs; a deny holds the action as the loop proposed it, and why.
  @override
  Uint8List toEntryBody() => DecisionBody(
    ObjectId.parse(proposed.hex)!, // same digest
    switch (decision) {
      final Allow<Object> allow => allow.addressedTo,
      Deny() => DenyHead.deny,
    },
    _jsonLine(
      JsonObject.of({
        'trajectory': trajectoryId.hex,
        'place': place.toJson(),
        'decision': _decisionToJson(decision),
      }),
    ),
  ).encode();

  /// [body] read by [reader]: [ForThisDriver] with the allow when it is
  /// addressed to the reader's driver and, for a [SuitDriverWornBy], was
  /// decided on the trajectory now wearing that suit; [NotForThisDriver]
  /// for a deny, a refusal or an allow addressed to another driver; and
  /// [NotForThisWearing] for an allow to a suit's driver decided on another
  /// trajectory, whose suit was worn under other terms. The driver skips
  /// both. A [DriverSharedBySuits] serves every trajectory, so no allow to
  /// it belongs to another wearing.
  ///
  /// Who it is for is read from the head alone, before the JSON after it,
  /// so an entry for another driver is skipped however its JSON reads.
  /// Throws a [FormatException] naming the part only when the head can't be
  /// read, or the entry is for [driver] and malformed.
  static ReadForDriver readForDriver(
    Uint8List body,
    DecisionReader reader, {
    String field = 'decided',
  }) {
    final driver = reader.driver;
    final parsed = _decisionBody(body, field);
    switch (parsed.head) {
      case DenyHead():
        return const NotForThisDriver._();
      case AllowHead(driver: final addressedTo) when addressedTo != driver.name:
        return const NotForThisDriver._();
      case AllowHead():
        break;
    }
    return switch (_readEntry(parsed, field)) {
      FlightDirectorDecisionOnAction(
        decision: final Allow<Object> allow,
        :final trajectoryId,
      )
          when allow.driver.name == driver.name &&
              reader is SuitDriverWornBy &&
              trajectoryId != reader.wornBy =>
        NotForThisWearing._(trajectoryId),
      FlightDirectorDecisionOnAction(decision: final Allow<Object> allow) &&
              final entry
          when allow.driver.name == driver.name =>
        ForThisDriver._(entry, allow),
      // The head named this driver, so an entry that is not its allow is
      // malformed: a refusal and a deny are refused under an allow head.
      FlightDirectorDecisionOnAction() ||
      FlightDirectorRefusalOfUndecidedEntry() => throw FormatException(
        '$field: not an allow to the driver its head names',
      ),
    };
  }

  /// [json], the line after the head [head] on the entry deciding
  /// [proposed], read back as [toEntryBody] wrote it, each part checked as
  /// its type checks it, through the same validators the decision was
  /// built with.
  static FlightDirectorDecisionOnAction _fromLine(
    JsonObject json,
    DecisionHead head,
    EntryId proposed,
    String field,
  ) => _at(field, () {
    _exactly(field, json, const {'trajectory', 'place', 'decision'});
    final decision = _decisionFromJson(
      json.raw('decision'),
      head,
      '$field.decision',
    );
    return FlightDirectorDecisionOnAction._(
      TrajectoryId.parse(json.string('trajectory')) ??
          (throw FormatException('$field.trajectory: not a trajectory')),
      PlaceInTrajectory.parse(json.raw('place')) ??
          (throw FormatException('$field.place: not a place')),
      decision,
      proposed: proposed,
    );
  });

  /// One line for a log: allow or deny, the case and where it goes, never a
  /// write's content or a request's body in full.
  @override
  String describe() => switch (decision) {
    AllowedRead(:final path, :final driver) => 'allow read $path to $driver',
    AllowedReadBytes(:final path, :final driver) =>
      'allow read bytes $path to $driver',
    AllowedWrite(:final file, :final driver) =>
      'allow write ${file.path} (${file.text.length} characters) to $driver',
    AllowedRun(:final program, :final file, :final driver) =>
      'allow run ${program.value} as $file to $driver',
    AllowedWebRequests(:final granted, :final driver) =>
      'allow ${granted.requests.length} web request(s) to '
          '${{for (final r in granted.requests) r.request.proposed.origin.value}.join(', ')} '
          'through $driver',
    AllowedFetch(:final granted, :final driver) =>
      'allow fetch from ${granted.fetch.origin.value} through $driver',
    AllowedModelCall(:final call, :final driver) =>
      'allow model call ${call.request.hex} through $driver',
    AllowedPost(:final granted, :final driver) =>
      'allow post as ${granted.asSignIn.name} through $driver',
    Deny(:final action, :final why) => 'deny ${_actionName(action)}: $why',
  };
}

/// What a driver's read of a decision entry came to: [ForThisDriver] or
/// [NotForThisDriver].
/// Who reads a decision entry for its allows: a driver serving one suit,
/// with the trajectory now wearing it, or a driver every suit shares.
sealed class DecisionReader {
  const DecisionReader();

  /// The driver an allow must be addressed to.
  Driver get driver;
}

/// A file or program driver, which serves one suit, read during the
/// wearing of that suit by [wornBy].
final class SuitDriverWornBy extends DecisionReader {
  const SuitDriverWornBy.file(FileDriver this.driver, {required this.wornBy});

  const SuitDriverWornBy.program(
    ProgramDriver this.driver, {
    required this.wornBy,
  });

  @override
  final Driver driver;

  /// The trajectory now wearing the driver's suit.
  final TrajectoryId wornBy;
}

/// The web driver or a model driver, which serves every suit's
/// trajectories.
final class DriverSharedBySuits extends DecisionReader {
  const DriverSharedBySuits.web(WebDriver this.driver);

  const DriverSharedBySuits.model(ModelDriver this.driver);

  @override
  final Driver driver;
}

sealed class ReadForDriver {
  const ReadForDriver();
}

/// An allow addressed to the reading driver: [allow] is [entry]'s
/// decision.
final class ForThisDriver extends ReadForDriver {
  const ForThisDriver._(this.entry, this.allow);

  final FlightDirectorDecisionOnAction entry;
  final Allow<Object> allow;
}

/// A deny, a refusal, or an allow addressed to another driver: nothing for
/// this driver.
final class NotForThisDriver extends ReadForDriver {
  const NotForThisDriver._();
}

/// An allow addressed to the reading driver but decided on [decidedFor],
/// not the trajectory now wearing its suit: decided under that wearing's
/// terms, such as its network, so not to be carried out in this one.
final class NotForThisWearing extends ReadForDriver {
  const NotForThisWearing._(this.decidedFor);

  final TrajectoryId decidedFor;
}

/// [action], by name, for [FlightDirectorDecisionOnAction.describe].
String _actionName(Action<Object> action) => switch (action) {
  ReadAction(:final path) => 'read $path',
  ReadBytesAction(:final path) => 'read bytes $path',
  WriteAction(:final file) => 'write ${file.path}',
  RunAction(:final program) => 'run ${program.value}',
  MakeWebRequestsAction(:final requests) =>
    'web request(s) to '
        '${{for (final r in requests.requests) r.origin.value}.join(', ')}',
  FetchAction(:final fetch) => 'fetch from ${fetch.origin.value}',
  AskTheModelAction() => 'model call',
  PostAction() => 'post',
};

/// [decision] as its entry's JSON line holds it, beside the head that says
/// allow or deny.
Object? _decisionToJson(Decision decision) {
  Map<String, Object?> reliedOn() => {
    if (decision.reliedOn.isNotEmpty)
      'reliedOn': [for (final e in decision.reliedOn) e.hex],
  };
  Map<String, Object?> by(AllowedBy? by) => {if (by != null) 'by': by.toJson()};
  return switch (decision) {
    Deny(:final action, :final reason) => {
      'action': action.toJson(),
      'why': reason.toJson(),
      ...reliedOn(),
    },
    AllowedRead(:final path, by: final allowedBy) => {
      'read': {'path': path.toJson(), ...by(allowedBy), ...reliedOn()},
    },
    AllowedReadBytes(:final path, by: final allowedBy) => {
      'readBytes': {'path': path.toJson(), ...by(allowedBy), ...reliedOn()},
    },
    AllowedWrite(:final file, by: final allowedBy) => {
      'write': {'file': file.toJson(), ...by(allowedBy), ...reliedOn()},
    },
    AllowedRun(:final program, :final args, :final file, by: final allowedBy) =>
      {
        'run': {
          'program': program.value,
          'args': args.toJson(),
          'file': file.toJson(),
          ...by(allowedBy),
          ...reliedOn(),
        },
      },
    AllowedWebRequests(:final granted) => {
      'makeWebRequests': {
        'requests': [
          for (final r in granted.requests)
            {
              'request': encodeProposedRequest(r.request.proposed),
              'redirects': encodeRedirectRule(r.request.redirects),
              'keeps': encodeResponseBodyRule(r.request.keeps),
              ...by(r.by),
            },
        ],
        ...reliedOn(),
      },
    },
    AllowedFetch(:final granted) => {
      'fetch': {
        'request': granted.fetch.toJson(),
        'redirects': encodeRedirectRule(granted.request.redirects),
        'keeps': encodeResponseBodyRule(granted.request.keeps),
        ...by(granted.by),
        ...reliedOn(),
      },
    },
    AllowedModelCall(:final call, :final granted) => {
      'model': {
        'request': call.request.hex,
        'granted': _callSettingsToJson(granted),
        ...reliedOn(),
      },
    },
    AllowedPost(:final granted, by: final allowedBy) => {
      'post': {'granted': granted.toJson(), ...by(allowedBy), ...reliedOn()},
    },
  };
}
