part of 'entries.dart';

/// What the flight director decided about one action: an [Allow] of the
/// case for its action, or a [Deny]. Made by the flight director from the
/// proposal it answers, through each case's `of`, or read back from its
/// logbook entry.
sealed class Decision {
  const Decision();

  /// The logbook entries the flight director read to decide, beyond the
  /// rules: what held for the trajectory at that moment, such as the lease
  /// of the bot it may post as. Empty when the rules alone decided.
  List<EntryId> get reliedOn;
}

/// No driver carries out [action], because of [reason]; its continuation
/// is handed [NothingRan] with [why].
final class Deny extends Decision {
  Deny._(this.action, this.reason, List<EntryId> reliedOn)
    : reliedOn = List.unmodifiable(reliedOn);

  /// [action], as the loop proposed it, denied because of [reason], having
  /// read [reliedOn].
  factory Deny.of(
    Action<Object> action,
    DenialReason reason,
    List<EntryId> reliedOn,
  ) = Deny._;

  /// The action as the loop proposed it.
  final Action<Object> action;

  final DenialReason reason;

  @override
  final List<EntryId> reliedOn;

  /// Why, in words, for the model.
  String get why => reason.why;

  /// Whom it was denied by.
  DecidedBy get by => reason.by;
}

/// A driver may carry the action out: one case per kind of action, each
/// holding exactly what runs, built from the proposal it answers. [O] is
/// what its action gives back.
///
/// Every allow is addressed to one [driver] until [validUntil]: the logbook
/// lets only that driver take it, and only before then. Each case fixes
/// which kind of driver, so an allow can't be addressed to a driver of
/// another kind.
sealed class Allow<O extends Object> extends Decision {
  Allow._(DateTime validUntil, List<EntryId> reliedOn)
    : validUntil = DateTime.fromMillisecondsSinceEpoch(
        validUntil.millisecondsSinceEpoch,
        isUtc: true,
      ),
      reliedOn = List.unmodifiable(reliedOn);

  /// The driver that may take this allow.
  Driver get driver;

  /// The last instant, by the logbook's clock, a take is accepted, in UTC
  /// to the millisecond, as the head writes it.
  final DateTime validUntil;

  @override
  final List<EntryId> reliedOn;

  /// The entries [driver] may read under this allow, in order: none but
  /// for a model call.
  Set<EntryId> get reads => const {};

  /// The head the logbook reads from the decision entry.
  AllowHead get addressedTo => AllowHead(
    driver.name,
    validUntil,
    reads: {for (final id in reads) ObjectId.parse(id.hex)!}, // same digest
  );

  /// [outcome] as the outcome entry holds it, its output written as the
  /// action vocabulary writes this case's output. Through an
  /// `Allow<Object>`, passing another allow's outcome compiles and fails at
  /// run time with a TypeError, since Dart checks a covariant parameter on
  /// call.
  JsonObject outcomeToJson(Outcome<O> outcome) => outcome.toJson(_outputToJson);

  Object? _outputToJson(O output);
}

/// A read of [path] as text.
final class AllowedRead extends Allow<ReadResult> {
  AllowedRead._(
    this.path, {
    required this.by,
    required this.driver,
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) : super._(validUntil, reliedOn);

  factory AllowedRead.of(
    RelativePath path, {
    required AllowedByRowOrPerson? by,
    required FileDriver driver,
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) = AllowedRead._;

  final RelativePath path;

  /// The row or the person that allowed it; null when no rule governs it
  /// and the file driver's root alone bounds it.
  final AllowedByRowOrPerson? by;

  @override
  final FileDriver driver;

  @override
  Object? _outputToJson(ReadResult output) => output.toJson();
}

/// A read of [path]'s exact bytes.
final class AllowedReadBytes extends Allow<BytesReadResult> {
  AllowedReadBytes._(
    this.path, {
    required this.by,
    required this.driver,
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) : super._(validUntil, reliedOn);

  factory AllowedReadBytes.of(
    RelativePath path, {
    required AllowedByRowOrPerson? by,
    required FileDriver driver,
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) = AllowedReadBytes._;

  final RelativePath path;

  /// As [AllowedRead.by].
  final AllowedByRowOrPerson? by;

  @override
  final FileDriver driver;

  @override
  Object? _outputToJson(BytesReadResult output) => output.toJson();
}

/// A write of [file].
final class AllowedWrite extends Allow<Wrote> {
  AllowedWrite._(
    this.file, {
    required this.by,
    required this.driver,
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) : super._(validUntil, reliedOn);

  factory AllowedWrite.of(
    FileText file, {
    required AllowedByRowOrPerson? by,
    required FileDriver driver,
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) = AllowedWrite._;

  final FileText file;

  /// As [AllowedRead.by].
  final AllowedByRowOrPerson? by;

  @override
  final FileDriver driver;

  @override
  Object? _outputToJson(Wrote output) => output.toJson();
}

/// A run of [program] with [args], starting the program at [file].
final class AllowedRun extends Allow<RunResult> {
  AllowedRun._(
    this.program,
    this.args, {
    required this.file,
    required this.by,
    required this.driver,
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) : super._(validUntil, reliedOn);

  /// A run of [program] with [args], starting the file [program] names in
  /// [programsIn], so the file is never one the program does not name.
  factory AllowedRun.of(
    ProgramName program,
    Args args, {
    required ProgramsFolder programsIn,
    required AllowedRunBy by,
    required ProgramDriver driver,
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) => AllowedRun._(
    program,
    args,
    file: programsIn.fileFor(program),
    by: by,
    driver: driver,
    validUntil: validUntil,
    reliedOn: reliedOn,
  );

  final ProgramName program;
  final Args args;

  /// The file the driver starts: its executor's first argument, as given.
  /// Always the file [program] names, in the folder the ruling gave.
  final AbsoluteProgramPath file;
  final AllowedRunBy by;

  @override
  final ProgramDriver driver;

  @override
  Object? _outputToJson(RunResult output) => output.toJson();
}

/// Web requests, exactly [granted]'s, in order, each bound to its own
/// redirect rule and written with the row or person that granted it.
final class AllowedWebRequests extends Allow<List<WebResponse>> {
  AllowedWebRequests._(
    this.granted, {
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) : super._(validUntil, reliedOn);

  factory AllowedWebRequests.of(
    GrantedWebRequests granted, {
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) = AllowedWebRequests._;

  final GrantedWebRequests granted;

  @override
  WebDriver get driver => WebDriver.web;

  @override
  Object? _outputToJson(List<WebResponse> output) => [
    for (final r in output) encodeWebResponse(r),
  ];
}

/// A fetch: [granted]'s one GET, bound to its redirect rule.
final class AllowedFetch extends Allow<WebResponse> {
  AllowedFetch._(
    this.granted, {
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) : super._(validUntil, reliedOn);

  factory AllowedFetch.of(
    GrantedFetch granted, {
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) = AllowedFetch._;

  final GrantedFetch granted;

  @override
  WebDriver get driver => WebDriver.web;

  @override
  Object? _outputToJson(WebResponse output) => encodeWebResponse(output);
}

/// The model call [call], going out as [granted].
final class AllowedModelCall extends Allow<ModelOutput> {
  AllowedModelCall._(
    this.request,
    this.granted, {
    required this.driver,
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) : super._(validUntil, reliedOn);

  factory AllowedModelCall.of(
    ModelRequestAsRead request,
    CallSettingsGranted granted, {
    required ModelDriver driver,
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) = AllowedModelCall._;

  /// The call, with the pieces its request was checked to name.
  final ModelRequestAsRead request;
  final CallSettingsGranted granted;

  ModelRequestEntryId get call => request.call;

  /// The request entry, then its pieces: all the driver reads to send it.
  @override
  Set<EntryId> get reads => request.reads;

  /// The model driver [granted]'s sign-in maps to.
  @override
  final ModelDriver driver;

  /// What let it through, read from [granted], so the two can't disagree.
  AllowedBy get by => granted.allowedBy;

  @override
  Object? _outputToJson(ModelOutput output) => output.toJson();
}

/// A post into the trajectory's own conversation: exactly what [granted]
/// holds, drawn from this proposal's content by the endpoint's writer when
/// it was decided, posted to the endpoint the docking station recorded, as
/// the sign-in the ruling granted. Sent by the web driver, as web requests,
/// so [granted] is never a post through a driver.
final class AllowedPost extends Allow<List<PostedMessage>> {
  AllowedPost._(
    this.granted, {
    required this.by,
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) : super._(validUntil, reliedOn);

  factory AllowedPost.of(
    GrantToPostAsWebRequests granted, {
    required AllowedByRow by,
    required DateTime validUntil,
    required List<EntryId> reliedOn,
  }) = AllowedPost._;

  final GrantToPostAsWebRequests granted;

  /// The row that let it through.
  final AllowedByRow by;

  @override
  WebDriver get driver => WebDriver.web;

  @override
  Object? _outputToJson(List<PostedMessage> output) => [
    for (final message in output) encodePostedMessage(message),
  ];
}

/// A [MakeWebRequestsAction]'s requests, each bound to its own redirect rule,
/// with the row or person that granted that rule: never empty, never a GET.
final class GrantedWebRequests {
  GrantedWebRequests._(
    List<({GrantedRequest request, AllowedByRowOrPerson by})> requests,
  ) : requests = List.unmodifiable(requests);

  /// [asked], each request bound to its rule; null when they aren't
  /// [ChangingRequests] or [GrantedRequest.under] refuses one. The one way
  /// a grant is made, from a ruling or from the logbook.
  static GrantedWebRequests? of(
    List<
      ({
        ProposedRequest request,
        RedirectRule rule,
        ResponseBodyRule keeps,
        AllowedByRowOrPerson by,
      })
    >
    asked,
  ) {
    if (ChangingRequests.of([for (final a in asked) a.request]) == null) {
      return null;
    }
    final granted = <({GrantedRequest request, AllowedByRowOrPerson by})>[];
    for (final a in asked) {
      final bound = GrantedRequest.under(a.request, a.rule, keeps: a.keeps);
      if (bound == null) return null;
      granted.add((request: bound, by: a.by));
    }
    return GrantedWebRequests._(granted);
  }

  /// Each request this lets out, in order, with what granted its rule.
  final List<({GrantedRequest request, AllowedByRowOrPerson by})> requests;
}

/// A [FetchAction]'s GET, bound to its redirect rule, with the row or
/// person that granted it.
final class GrantedFetch {
  const GrantedFetch._(this.fetch, this.request, this.by);

  /// [fetch]'s GET bound to [rule]; null when [GrantedRequest.under]
  /// refuses. The one way a grant is made, from a ruling or from the
  /// logbook.
  static GrantedFetch? of(
    WebFetch fetch,
    RedirectRule rule,
    ResponseBodyRule keeps,
    AllowedByRowOrPerson by,
  ) => switch (GrantedRequest.under(fetch.asRequest, rule, keeps: keeps)) {
    final bound? => GrantedFetch._(fetch, bound, by),
    null => null,
  };

  /// The fetch as asked: where, as whom, and what of the body to keep.
  final WebFetch fetch;

  /// What is sent.
  final GrantedRequest request;

  final AllowedByRowOrPerson by;
}

/// What [decision] changes outside the station: for an allow, what it
/// sends to or runs, every origin its redirect rules can reach included;
/// for a deny, what its action would have changed. A post changes nothing
/// to block on, since a post is never sealed.
Set<WhatAnActionChanges> changesOf(Decision decision) => switch (decision) {
  Deny(:final action) => WhatAnActionChanges.of(action),
  AllowedRead() ||
  AllowedReadBytes() ||
  AllowedModelCall() ||
  AllowedPost() => const {},
  AllowedWrite(:final file) => {ChangesFileAt(file.path)},
  AllowedRun(:final program) => {
    ChangesThroughProgram(program),
    const ChangesAnything(),
  },
  AllowedWebRequests(:final granted) => {
    for (final r in granted.requests) ..._changesOfRequest(r.request),
  },
  AllowedFetch(:final granted) => _changesOfRequest(granted.request),
};

/// [granted]'s origin, and every origin its redirect rule lets it reach.
Set<WhatAnActionChanges> _changesOfRequest(GrantedRequest granted) => {
  ChangesAtOrigin(granted.proposed.origin),
  ...switch (granted.redirects) {
    FollowsNoRedirect() => const <WhatAnActionChanges>{},
    RedirectsStayUnder(:final under) => {ChangesAtOrigin(under.origin)},
    RedirectsTo(:final sites) => {
      for (final s in sites) ChangesAtOrigin(s.origin),
    },
    RedirectsToAnyPublicSite() => {const ChangesAtAnyOrigin()},
  },
};
