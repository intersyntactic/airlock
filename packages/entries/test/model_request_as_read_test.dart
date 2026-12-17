import 'dart:convert';
import 'dart:typed_data';

import 'package:is_action_vocabulary/is_action_vocabulary.dart'
    show ModelRequestEntryId;
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart'
    show ModelRequestFromPieces, ModelRequestPiece;
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show Kind, SenderWritableKind;
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_flight_rules/is_flight_rules.dart'
    show
        ModelRequestEntryMissing,
        ModelRequestEntryOfWrongKind,
        ModelRequestEntryUnreadable,
        ModelRequestNotAsNamed,
        ModelRequestTextDoesNotMatchHash,
        TextOfModelRequest;
import 'package:test/test.dart';

import 'fixtures.dart';

void main() {
  final asked = modelRequestOf(
    ['You are terse.'],
    ['Say hi.', ' The secret is 42.'],
  );
  final system = pieceSaying('You are terse.', previous: 'system');
  final hi = pieceSaying('Say hi.', previous: 'hi');

  /// A request whose system prompt is [system] and whose request is [hi]
  /// then [last], whose text is [lastText], hashed as that text; with
  /// every entry it names.
  ({ModelRequestEntryId call, List<Uint8List> entries}) namingLast(
    Uint8List last, {
    String lastText = ' Now.',
    SenderWritableKind? kind,
  }) {
    final named = requestNaming(
      systemPrompt: [system],
      systemPromptText: 'You are terse.',
      request: [hi, last],
      requestText: 'Say hi.$lastText',
      kind: kind,
    );
    return (call: named.call, entries: [named.request, system, hi, last]);
  }

  ModelRequestNotAsNamed refused(
    ModelRequestEntryId call,
    Iterable<Uint8List> entries,
  ) => switch (ModelRequestAsRead.of(call, entries)) {
    ModelRequestReadNotAsNamed(:final why) => why,
    ModelRequestAsRead() => fail('read as named'),
  };

  ModelRequestAsRead asNamed(
    ModelRequestEntryId call,
    Iterable<Uint8List> entries,
  ) => switch (ModelRequestAsRead.of(call, entries)) {
    final ModelRequestAsRead read => read,
    ModelRequestReadNotAsNamed(:final why) => fail('not as named: $why'),
  };

  test('a request read as named lists the request, then the system '
      "prompt's pieces, then the request's", () {
    final read = asNamed(asked.call, asked.entries);
    expect(read.call.request, asked.call.request);
    expect(read.reads.toList(), [
      asked.call.request,
      ...asked.systemPromptPieces,
      ...asked.requestPieces,
    ]);
  });

  test('an entry the request does not name is not listed', () {
    final extra = storedEntry(ModelRequestPiece.kind, '{"text": "spare"}');
    final read = asNamed(asked.call, [...asked.entries, extra]);
    expect(read.reads, isNot(contains(idOfStored(extra))));
    expect(read.reads.length, 4);
  });

  test("bytes filed under another entry's id are never checked as it", () {
    // The request names a harmless piece; what is handed over is another
    // piece's bytes. Its id is worked out from its bytes, so the harmless
    // piece is missing and the other is never read.
    final harmless = pieceSaying(' Now.', previous: 'harmless');
    final secret = pieceSaying(' The secret.', previous: 'harmless');
    final named = namingLast(harmless);
    final swapped = [...named.entries.take(3), secret];
    final refusal = refused(named.call, swapped);
    expect(refusal, isA<ModelRequestEntryMissing>());
    expect(refusal.entry, idOfStored(harmless));
  });

  test('a piece named twice is listed once, as its head reads it back', () {
    final once = pieceSaying('Hi.');
    final named = requestNaming(
      systemPrompt: [once],
      systemPromptText: 'Hi.',
      request: [once],
      requestText: 'Hi.',
    );
    final read = asNamed(named.call, [named.request, once]);
    expect(read.pieces, [idOfStored(once)]);
    expect(read.reads.toList(), [named.call.request, idOfStored(once)]);
  });

  test('each way an entry fails names that entry, and only it', () {
    final wrongKind = storedEntry(
      ModelRequestFromPieces.kind,
      '{"text": " Now."}',
    );
    final badJson = storedEntry(ModelRequestPiece.kind, '{"text": 1}');
    final extraKey = storedEntry(
      ModelRequestPiece.kind,
      '{"text": " Now.", "more": 1}',
    );
    final noLines = Uint8List.fromList(utf8.encode('one line only'));
    final notUtf8 = Uint8List.fromList([
      ...utf8.encode('model-request-piece\nbefore\n'),
      0xff,
      0xfe,
    ]);
    final previousNotUtf8 = Uint8List.fromList([
      ...utf8.encode('model-request-piece\n'),
      0xff,
      ...utf8.encode('\n{"text": " Now."}'),
    ]);
    final missingRequest = namingLast(pieceSaying(' Now.'));
    final requestOfWrongKind = namingLast(
      pieceSaying(' Now.'),
      kind: ModelRequestPiece.kind,
    );
    final unreadableRequest = (
      call: ModelRequestEntryId(
        request: idOfStored(
          storedEntry(ModelRequestFromPieces.kind, 'not json'),
        ),
      ),
      entries: [storedEntry(ModelRequestFromPieces.kind, 'not json')],
    );
    final requestOfWrongShape = (
      call: ModelRequestEntryId(
        request: idOfStored(storedEntry(ModelRequestFromPieces.kind, '{}')),
      ),
      entries: [storedEntry(ModelRequestFromPieces.kind, '{}')],
    );
    for (final (call, entries, failed, kind) in [
      (
        missingRequest.call,
        missingRequest.entries.skip(1),
        missingRequest.call.request,
        ModelRequestEntryMissing,
      ),
      (
        requestOfWrongKind.call,
        requestOfWrongKind.entries,
        requestOfWrongKind.call.request,
        ModelRequestEntryOfWrongKind,
      ),
      (
        unreadableRequest.call,
        unreadableRequest.entries,
        unreadableRequest.call.request,
        ModelRequestEntryUnreadable,
      ),
      (
        namingLast(wrongKind).call,
        namingLast(wrongKind).entries,
        idOfStored(wrongKind),
        ModelRequestEntryOfWrongKind,
      ),
      (
        requestOfWrongShape.call,
        requestOfWrongShape.entries,
        requestOfWrongShape.call.request,
        ModelRequestEntryUnreadable,
      ),
      (
        namingLast(extraKey).call,
        namingLast(extraKey).entries,
        idOfStored(extraKey),
        ModelRequestEntryUnreadable,
      ),
      (
        namingLast(badJson).call,
        namingLast(badJson).entries,
        idOfStored(badJson),
        ModelRequestEntryUnreadable,
      ),
      (
        namingLast(noLines).call,
        namingLast(noLines).entries,
        idOfStored(noLines),
        ModelRequestEntryUnreadable,
      ),
      (
        namingLast(notUtf8).call,
        namingLast(notUtf8).entries,
        idOfStored(notUtf8),
        ModelRequestEntryUnreadable,
      ),
      (
        namingLast(previousNotUtf8).call,
        namingLast(previousNotUtf8).entries,
        idOfStored(previousNotUtf8),
        ModelRequestEntryUnreadable,
      ),
      (
        namingLast(pieceSaying(' Now.'), lastText: ' Later.').call,
        namingLast(pieceSaying(' Now.'), lastText: ' Later.').entries,
        namingLast(pieceSaying(' Now.'), lastText: ' Later.').call.request,
        ModelRequestTextDoesNotMatchHash,
      ),
    ]) {
      final refusal = refused(call, entries);
      expect(refusal.runtimeType, kind, reason: '$failed');
      expect(refusal.entry, failed, reason: '$kind');
    }
  });

  test('a piece missing from the entries is missing', () {
    final last = pieceSaying(' Now.');
    final named = namingLast(last);
    final refusal = refused(named.call, named.entries.take(3));
    expect(refusal, isA<ModelRequestEntryMissing>());
    expect(refusal.entry, idOfStored(last));
  });

  test('a text that does not match its hash says which text', () {
    final wrongSystem = requestNaming(
      systemPrompt: [system],
      systemPromptText: 'You are verbose.',
      request: [hi],
      requestText: 'Say hi.',
    );
    expect(
      (refused(wrongSystem.call, [wrongSystem.request, system, hi])
              as ModelRequestTextDoesNotMatchHash) // cast-ok: it refuses
          .text,
      TextOfModelRequest.systemPrompt,
    );
    final wrongRequest = namingLast(pieceSaying(' Now.'), lastText: ' Later.');
    expect(
      (refused(wrongRequest.call, wrongRequest.entries)
              as ModelRequestTextDoesNotMatchHash) // cast-ok: it refuses
          .text,
      TextOfModelRequest.request,
    );
  });

  test('the first entry to fail, in reads order, is the one named', () {
    final badSystem = storedEntry(Kind.parse('other')!, '{}');
    final last = pieceSaying(' Now.');
    final named = requestNaming(
      systemPrompt: [badSystem],
      systemPromptText: 'You are terse.',
      request: [hi, last],
      requestText: 'Say hi. Now.',
    );
    // The last piece is missing too, but the system prompt's comes first.
    final refusal = refused(named.call, [named.request, badSystem, hi]);
    expect(refusal.entry, idOfStored(badSystem));
  });

  test("a refusal's words never hold what an entry holds", () {
    final secret = pieceSaying(' The secret is 42.');
    for (final refusal in [
      refused(namingLast(secret).call, namingLast(secret).entries.take(3)),
      refused(
        namingLast(secret, lastText: ' The secret is 43.').call,
        namingLast(secret, lastText: ' The secret is 43.').entries,
      ),
    ]) {
      expect(refusal.why, isNot(contains('secret')));
      expect(refusal.why, isNot(contains('42')));
      expect(refusal.why, isNot(contains(idOfStored(secret).hex)));
    }
  });
}
