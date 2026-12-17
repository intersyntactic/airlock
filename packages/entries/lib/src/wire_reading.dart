part of 'entries.dart';

/// [raw] as the decision under [head], the lines the logbook read before
/// it, which alone say allow or deny. Under a [DenyHead], the action and
/// why. Under an [AllowHead], one object whose one key names the case, its
/// keys required and no others, rebuilt through the same validators it was
/// decided with, and addressed to the head's driver only when that driver
/// is of the case's kind.
Decision _decisionFromJson(Object? raw, DecisionHead head, String field) =>
    switch (head) {
      DenyHead() => _at(field, () {
        final json = _object(field, raw);
        const keys = {'action', 'why', 'reliedOn'};
        _exactly(field, json, keys);
        _noNulls(field, json, keys);
        return Deny._(
          _actionFromJson(json.object('action'), '$field.action'),
          DenialReason.fromJson(json.raw('why'), '$field.why'),
          _reliedOnFromJson(json, field),
        );
      }),
      final AllowHead head => _allowFromJson(raw, head, field),
    };

/// [json] read back as the action `Action.toJson` wrote, refusing any key
/// an action does not have, since `Action.read` passes over them. The one
/// place this package reads an action out of its own records.
Action<Object> _actionFromJson(JsonObject json, String field) {
  _exactly(field, json, const {'action', 'executable', 'input'});
  return switch (Action.read(json)) {
    final Action<Object> action => action,
    NotAnAction(:final why) => throw FormatException('$field: $why'),
  };
}

/// [raw] as the allow [_decisionToJson] wrote under [head].
Allow<Object> _allowFromJson(Object? raw, AllowHead head, String field) {
  final (kind, value) = _soleCase(raw, field, _AllowCase.values);
  final at = '$field.${kind.name}';
  return _at(at, () {
    if (kind != _AllowCase.model && head.reads.isNotEmpty) {
      throw FormatException('$at: only a model call reads entries');
    }
    final json = _object(at, value);
    void exactly(Set<String> keys) {
      _exactly(at, json, keys);
      _noNulls(at, json, keys);
    }

    final validUntil = head.validUntil;
    // Read on first use, inside a case, after its keys are checked.
    late final reliedOn = _reliedOnFromJson(json, at);
    T driverOf<T extends Driver>(T? driver) =>
        driver ??
        (throw FormatException('$at: addressed to a driver not of its kind'));
    AllowedByRowOrPerson? rowOrPerson(String part) => switch (json.raw(part)) {
      null => null,
      final by => _rowOrPersonRequired(by, '$at.$part'),
    };
    switch (kind) {
      case _AllowCase.read || _AllowCase.readBytes:
        exactly(const {'path', 'by', 'reliedOn'});
        final path = _namingField(RelativePath.fromJson)(
          json.raw('path'),
          '$at.path',
        );
        final driver = driverOf(FileDriver.named(head.driver));
        return kind == _AllowCase.read
            ? AllowedRead._(
                path,
                by: rowOrPerson('by'),
                driver: driver,
                validUntil: validUntil,
                reliedOn: reliedOn,
              )
            : AllowedReadBytes._(
                path,
                by: rowOrPerson('by'),
                driver: driver,
                validUntil: validUntil,
                reliedOn: reliedOn,
              );
      case _AllowCase.write:
        exactly(const {'file', 'by', 'reliedOn'});
        return AllowedWrite._(
          _namingField(FileText.fromJson)(json.raw('file'), '$at.file'),
          by: rowOrPerson('by'),
          driver: driverOf(FileDriver.named(head.driver)),
          validUntil: validUntil,
          reliedOn: reliedOn,
        );
      case _AllowCase.run:
        exactly(const {'program', 'args', 'file', 'by', 'reliedOn'});
        final program =
            ProgramName.parse(json.string('program')) ??
            (throw FormatException('$at.program: not a program'));
        final file = _namingField(_fromPlain(AbsoluteProgramPath.fromJson))(
          json.raw('file'),
          '$at.file',
        );
        if (!file.isNamedFor(program)) {
          throw FormatException('$at.file: not the file $program names');
        }
        return AllowedRun._(
          program,
          _namingField(_fromPlain(Args.fromJson))(json.raw('args'), '$at.args'),
          file: file,
          by: switch (AllowedBy.fromJson(json.raw('by'), '$at.by')) {
            final AllowedRunBy by => by,
            AllowedByStartingModel() => throw FormatException(
              '$at.by: not a row, the person or the makeup',
            ),
          },
          driver: driverOf(ProgramDriver.named(head.driver)),
          validUntil: validUntil,
          reliedOn: reliedOn,
        );
      case _AllowCase.makeWebRequests:
        exactly(const {'requests', 'reliedOn'});
        driverOf(WebDriver.named(head.driver));
        final asked = [
          for (final (i, r) in json.list('requests').indexed)
            _at('$at.requests[$i]', () {
              final path = '$at.requests[$i]';
              final one = _object(path, r);
              _exactly(path, one, const {
                'request',
                'redirects',
                'keeps',
                'by',
              });
              final request = decodeProposedRequest(one.value('request'));
              final keeps = decodeResponseBodyRule(one.value('keeps'));
              if (!keeps.pairsWith(request.keep)) {
                throw FormatException(
                  '$path.keeps: can not be granted to its request',
                );
              }
              return (
                request: request,
                rule: decodeRedirectRule(one.value('redirects')),
                keeps: keeps,
                by: _rowOrPersonRequired(one.raw('by'), '$path.by'),
              );
            }),
        ];
        return AllowedWebRequests._(
          GrantedWebRequests.of(asked) ??
              (throw FormatException(
                '$at.requests: not changing requests each granted its '
                'redirect rule',
              )),
          validUntil: validUntil,
          reliedOn: reliedOn,
        );
      case _AllowCase.fetch:
        exactly(const {'request', 'redirects', 'keeps', 'by', 'reliedOn'});
        driverOf(WebDriver.named(head.driver));
        final fetch = WebFetch.fromJson(json.value('request'));
        final keeps = decodeResponseBodyRule(json.value('keeps'));
        if (!keeps.pairsWith(fetch.keep)) {
          throw FormatException('$at.keeps: can not be granted to its fetch');
        }
        return AllowedFetch._(
          GrantedFetch.of(
                fetch,
                decodeRedirectRule(json.value('redirects')),
                keeps,
                _rowOrPersonRequired(json.raw('by'), '$at.by'),
              ) ??
              (throw FormatException(
                '$at.redirects: can not be granted to its fetch',
              )),
          validUntil: validUntil,
          reliedOn: reliedOn,
        );
      case _AllowCase.model:
        exactly(const {'request', 'granted', 'reliedOn'});
        final request = _entryId(json, 'request', at);
        final reads = [
          for (final id in head.reads) EntryId.parse(id.hex)!, // same digest
        ];
        if (reads.firstOrNull != request) {
          throw FormatException(
            '$at: its head does not read its request first',
          );
        }
        return AllowedModelCall._(
          ModelRequestAsRead._(
            ModelRequestEntryId(request: request),
            reads.skip(1),
          ),
          _callSettingsFromJson(json.raw('granted'), '$at.granted'),
          driver: driverOf(ModelDriver.named(head.driver)),
          validUntil: validUntil,
          reliedOn: reliedOn,
        );
      case _AllowCase.post:
        exactly(const {'granted', 'by', 'reliedOn'});
        driverOf(WebDriver.named(head.driver));
        return AllowedPost._(
          GrantToPostAsWebRequests.fromJson(json.value('granted')),
          by: switch (AllowedBy.fromJson(json.raw('by'), '$at.by')) {
            final AllowedByRow row => row,
            AllowedByStartingModel() ||
            AllowedByMakeup() ||
            AllowedByPerson() => throw FormatException(
              '$at.by: a post is allowed by a row',
            ),
          },
          validUntil: validUntil,
          reliedOn: reliedOn,
        );
    }
  });
}

/// The cases [_allowFromJson] reads, each an object.
enum _AllowCase implements _WireCase {
  read,
  readBytes,
  write,
  run,
  makeWebRequests,
  fetch,
  model,
  post;

  @override
  bool get bare => false;
}

/// [raw] as a row or the person, which it must be.
AllowedByRowOrPerson _rowOrPersonRequired(Object? raw, String field) =>
    switch (AllowedBy.fromJson(raw, field)) {
      final AllowedByRowOrPerson by => by,
      AllowedByStartingModel() || AllowedByMakeup() => throw FormatException(
        '$field: not a row or the person',
      ),
    };

/// [json]'s `reliedOn`, absent when empty.
List<EntryId> _reliedOnFromJson(JsonObject json, String field) => [
  for (final (i, hex) in (json.stringsOrNull('reliedOn') ?? []).indexed)
    EntryId.parse(hex) ??
        (throw FormatException('$field.reliedOn[$i]: not an entry id')),
];

/// One case of a sealed type as the logbook names it: its [name] is the
/// wire key, and a [bare] case is written as that word alone, carrying
/// nothing.
abstract interface class _WireCase implements Enum {
  bool get bare;
}

/// The one case of [cases] that [raw] names, a bare word or an object with
/// exactly one key, and that key's value; a [FormatException] naming
/// [field] otherwise. A path is only ever built from a case in [cases], so
/// no refusal repeats what was read.
(C, Object?) _soleCase<C extends _WireCase>(
  Object? raw,
  String field,
  List<C> cases,
) {
  final byName = cases.asNameMap();
  if (raw is String) {
    return switch (byName[raw]) {
      final C c when c.bare => (c, null),
      _ => throw FormatException('$field: not a case'),
    };
  }
  final object = _object(field, raw);
  if (object.keys.length != 1) {
    throw FormatException('$field: not one case');
  }
  return switch (byName[object.keys.single]) {
    null => throw FormatException('$field: not a case'),
    // A bare case carries nothing, so as an object its value would be
    // dropped on reading.
    final C c when c.bare => throw FormatException(
      '$field.${c.name}: carries no value, so is a bare word',
    ),
    final C c => (c, object.raw(c.name)),
  };
}

/// What [read] reads from an object at [field], a field of the wrong shape
/// named by its dotted path from [field]: checked_json names it by its key
/// alone.
T _at<T>(String field, T Function() read) {
  try {
    return read();
  } on JsonFieldException catch (e) {
    throw FormatException(
      '${e.path.isEmpty ? field : '$field.${e.path}'}: not ${e.wanted}',
    );
  }
}

/// [json] as an object at [field], for a value a codec hands over
/// undecoded.
JsonObject _object(String field, Object? json) =>
    JsonObject.parse(json) ?? (throw FormatException('$field: not an object'));

/// Throws when one of [keys] is written as null in [json]: a reader can't
/// tell it from an absent key, so the writer never writes one. Only [keys]
/// are looked at, so a refusal only ever names a key this package wrote.
void _noNulls(String field, JsonObject json, Set<String> keys) {
  for (final key in keys) {
    if (json.has(key) && json.raw(key) == null) {
      throw FormatException('$field.$key: null');
    }
  }
}

/// Throws unless every key of [json] is one of [keys].
void _exactly(String field, JsonObject json, Set<String> keys) {
  final unexpected = json.keys.where((k) => !keys.contains(k));
  if (unexpected.isNotEmpty) {
    throw FormatException('$field: carries a key not expected here');
  }
}

/// [fromJson] as a reader whose refusals name the field it read, as a plain
/// [FormatException].
T Function(Object? json, String field) _namingField<T>(
  T Function(Object? json) fromJson,
) => (json, field) {
  try {
    return fromJson(json);
  } on JsonFieldException catch (e) {
    throw FormatException(
      '${e.path.isEmpty ? field : '$field.${e.path}'}: not ${e.wanted}',
    );
  } on FormatException catch (e) {
    throw FormatException('$field: ${e.message}');
  }
};

/// [fromJson], which reads a [JsonValue], as a reader of a plain decoded
/// value; one that is not JSON is a [JsonFieldException] at its root.
T Function(Object? json) _fromPlain<T>(T Function(JsonValue json) fromJson) =>
    (json) => fromJson(JsonValue.parse(json));

/// [json] as the one line after an entry's head.
Uint8List _jsonLine(JsonObject json) => utf8.encode('${jsonEncode(json)}\n');

/// [rest], the bytes after an entry's head, as exactly one line of JSON:
/// UTF-8, one object, one newline at its end. Anything else throws a
/// [FormatException] naming [field].
JsonObject _oneJsonLine(Uint8List rest, String field) {
  final String text;
  try {
    text = utf8.decode(rest);
  } on FormatException {
    throw FormatException('$field: not UTF-8 after the head');
  }
  if (!text.endsWith('\n') || text.indexOf('\n') != text.length - 1) {
    throw FormatException('$field: not one line of JSON after the head');
  }
  try {
    return JsonObject.decode(text.substring(0, text.length - 1));
  } on FormatException catch (e) {
    throw FormatException('$field: not a JSON object: ${e.message}');
  }
}

EntryId _entryId(JsonObject json, String key, String field) =>
    EntryId.parse(_string(json, key, field)) ??
    (throw FormatException('$field.$key: not an entry id'));

RuleName _ruleName(JsonObject json, String key, String field) =>
    RuleName.parse(_string(json, key, field)) ??
    (throw FormatException('$field.$key: not a rule name'));

Effort _effort(JsonObject json, String key, String field) =>
    Effort.parse(_string(json, key, field)) ??
    (throw FormatException('$field.$key: not an effort level'));

/// [json]'s [key], which must be a string.
String _string(JsonObject json, String key, String field) =>
    switch (json.raw(key)) {
      final String s => s,
      _ => throw FormatException('$field.$key: not a string'),
    };

ModelAndAccount _settings(JsonObject json, String field) {
  try {
    return ModelAndAccount.fromJson(json.raw('settings'));
  } on JsonFieldException catch (e) {
    throw FormatException(
      '$field.settings${e.path.isEmpty ? '' : '.${e.path}'}: not ${e.wanted}',
    );
  } on FormatException catch (e) {
    throw FormatException('$field.settings: ${e.message}');
  }
}
