part of 'entries.dart';

// A model call names a model-request entry on its trajectory's chain, which
// names the pieces each text is made of. The flight director reads them,
// joins each text's pieces, checks the join against its sha256, and lists
// exactly those entries in the allow's head, so what it allows is what the
// model driver sends.

/// What checking a model call's entries came to: [ModelRequestAsRead], or
/// [ModelRequestReadNotAsNamed] saying which entry failed and how.
sealed class ModelRequestReading {
  const ModelRequestReading();
}

/// A model call whose [ModelRequestFromPieces] entry and every piece it
/// names were read, each of its kind and readable, and each text joining
/// to its sha256: what an [AllowedModelCall] holds.
///
/// It holds ids only, each worked out from the bytes it was checked
/// against, so the entries [reads] names are the ones checked. Made only
/// inside this package: by [of], which checks, or read back from a
/// decision, as the flight director recorded it. It names no trajectory
/// and [of] checks none: [ProposalToDecide.decided] compares the
/// trajectory its entries were read from with the call's, and that label
/// is only as true as the reader that set it.
final class ModelRequestAsRead extends ModelRequestReading {
  ModelRequestAsRead._(this.call, Iterable<EntryId> pieces)
    : pieces = List.unmodifiable(pieces.toSet());

  /// [call] checked against [stored], entries as the logbook stores them
  /// (`<kind>`, `<previous>`, then the body), each named by [ObjectId.of]
  /// its bytes, never by an id passed in. The request is the entry named
  /// [ModelRequestEntryId.request], and each piece the entry its id names;
  /// one not among [stored], as one not on the call's trajectory is, is
  /// missing. Bytes that don't split into those three, or aren't UTF-8,
  /// are unreadable. Entries the request doesn't name are ignored. The
  /// first entry that fails, in [reads] order, is the one named; then a
  /// text whose pieces don't join to its sha256, the system prompt first.
  static ModelRequestReading of(
    ModelRequestEntryId call,
    Iterable<Uint8List> stored,
  ) => switch (_firstNotAsNamed(call, stored)) {
    (why: final why?, pieces: _) => ModelRequestReadNotAsNamed._(why),
    (why: null, :final pieces) => ModelRequestAsRead._(call, pieces),
  };

  /// The refusal naming the first entry that failed, or null with the
  /// pieces [call]'s request names, in order.
  static ({ModelRequestNotAsNamed? why, List<EntryId> pieces}) _firstNotAsNamed(
    ModelRequestEntryId call,
    Iterable<Uint8List> stored,
  ) {
    ({ModelRequestNotAsNamed? why, List<EntryId> pieces}) refuse(
      ModelRequestNotAsNamed why,
    ) => (why: why, pieces: const []);
    final byId = {
      for (final bytes in stored)
        EntryId.parse(ObjectId.of(bytes).hex)!: // same digest
        _kindAndBody(
          bytes,
        ),
    };
    final id = call.request;
    if (!byId.containsKey(id)) return refuse(ModelRequestEntryMissing(id));
    final request = byId[id];
    if (request == null) return refuse(ModelRequestEntryUnreadable(id));
    if (request.kind != ModelRequestFromPieces.kind) {
      return refuse(ModelRequestEntryOfWrongKind(id));
    }
    final ModelRequestFromPieces named;
    try {
      named = ModelRequestFromPieces.fromJson(JsonObject.decode(request.body));
    } on FormatException {
      return refuse(ModelRequestEntryUnreadable(id));
    }

    final systemPromptTexts = <String>[];
    final requestTexts = <String>[];
    final refused =
        _readPieces(named.systemPrompt, byId, systemPromptTexts) ??
        _readPieces(named.request, byId, requestTexts);
    if (refused != null) return refuse(refused);
    if (named.systemPrompt.join(systemPromptTexts) is! Ran<String>) {
      return refuse(
        ModelRequestTextDoesNotMatchHash(id, TextOfModelRequest.systemPrompt),
      );
    }
    if (named.request.join(requestTexts) is! Ran<String>) {
      return refuse(
        ModelRequestTextDoesNotMatchHash(id, TextOfModelRequest.request),
      );
    }
    return (
      why: null,
      pieces: [...named.systemPrompt.pieces, ...named.request.pieces],
    );
  }

  /// [bytes] as the logbook stores an entry, split into its kind and body;
  /// null when they don't split into kind, previous and body, or aren't
  /// UTF-8. The kind is null when its line names no kind.
  static ({Kind? kind, String body})? _kindAndBody(Uint8List bytes) {
    final first = bytes.indexOf(0x0a);
    final second = first < 0 ? -1 : bytes.indexOf(0x0a, first + 1);
    if (second < 0) return null;
    try {
      // The previous line is decoded only to refuse bytes that aren't UTF-8.
      utf8.decode(Uint8List.sublistView(bytes, first + 1, second));
      return (
        kind: Kind.read(utf8.decode(Uint8List.sublistView(bytes, 0, first))),
        body: utf8.decode(Uint8List.sublistView(bytes, second + 1)),
      );
    } on FormatException {
      return null;
    }
  }

  /// Adds the text of each of [text]'s pieces, read from [byId] (a null
  /// value is unreadable), to [texts] in order; the refusal naming the
  /// first that fails, or null.
  static ModelRequestNotAsNamed? _readPieces(
    TextFromPieces text,
    Map<EntryId, ({Kind? kind, String body})?> byId,
    List<String> texts,
  ) {
    for (final piece in text.pieces) {
      if (!byId.containsKey(piece)) return ModelRequestEntryMissing(piece);
      final entry = byId[piece];
      if (entry == null) return ModelRequestEntryUnreadable(piece);
      if (entry.kind != ModelRequestPiece.kind) {
        return ModelRequestEntryOfWrongKind(piece);
      }
      try {
        texts.add(
          ModelRequestPiece.fromJson(JsonObject.decode(entry.body)).text,
        );
      } on FormatException {
        return ModelRequestEntryUnreadable(piece);
      }
    }
    return null;
  }

  /// The call, whose request entry was read.
  final ModelRequestEntryId call;

  /// The pieces read: the system prompt's, then the request's, in order,
  /// each once, so a decision read back from its head's `reads` holds the
  /// same list.
  final List<EntryId> pieces;

  /// The entries the model driver may read: the request, then [pieces],
  /// each once, in that order.
  Set<EntryId> get reads => {call.request, ...pieces};
}

/// A model call whose entries are not as its request names them, because
/// of [why], which names the entry that failed.
final class ModelRequestReadNotAsNamed extends ModelRequestReading {
  const ModelRequestReadNotAsNamed._(this.why);

  final ModelRequestNotAsNamed why;
}
