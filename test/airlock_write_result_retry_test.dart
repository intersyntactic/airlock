import 'dart:convert';
import 'dart:typed_data';

import 'package:is_airlock/is_airlock.dart';
import 'package:is_logbook_format/is_logbook_format.dart'
    show
        RefusalWithoutDetail,
        RefusedDecidedAgain,
        RefusedMissionEnded,
        RefusedTrajectoryClosed,
        RefusedWithoutDetail;
import 'package:test/test.dart';

import 'fake_ids.dart';

/// A [SendsToTheLogbook] that runs [_script] one entry per call — an
/// [Exception] to throw, or an id to return — so a test can make a
/// specific call transiently fail without a real logbook.
final class _ScriptedLogbook implements SendsToTheLogbook {
  _ScriptedLogbook(this._script);

  final List<Object> _script;
  var calls = 0;

  @override
  Future<ObjectId> send(
    String kind,
    Uint8List body, {
    ObjectId? previous,
  }) async {
    calls++;
    final next = _script.removeAt(0);
    if (next is Exception) throw next;
    return next as ObjectId;
  }
}

ObjectId _id(String seed) => ObjectId.of(Uint8List.fromList(seed.codeUnits));

Never _unexpected(Reach _) => throw StateError('only a read is proposed here');

/// A refused read, decided the one way a decision is made: [writeResult]
/// only needs a decision [Airlock.writeDecision] already wrote.
AirlockDecisionOnAction _decided() {
  final storedRequest = Uint8List.fromList(
    utf8.encode(
      '${ActionProposedByAgentLoop.kind}\n-\n'
      '${jsonEncode({
        'program': 'read',
        'place': [0, 0, 0],
        'input': 'notes.txt',
      })}',
    ),
  );
  final record = (
    id: fakeTrajectoryId(Uint8List.fromList('trajectory'.codeUnits)),
    suit: Suit.parse('suit-1')!,
    reply: null,
  );
  return switch (ProposalToDecide.read(storedRequest, record)) {
    final ProposalToDecide proposal => proposal.decided(
      validUntil: DateTime.utc(2026),
      blocked: const <BlockingEntry>{},
      modelDriverOf: (_) => null,
      onRead: (_) => const Refuse(RefusedByRules('test')),
      onWrite: _unexpected,
      onStart: _unexpected,
      onWebRequests: _unexpected,
      onFetch: _unexpected,
      onModelCall: _unexpected,
      onReply: _unexpected,
    ),
    NotAProposalToDecide(:final why) => throw StateError(why),
  };
}

final _decision = _decided();

void main() {
  group('Airlock.writeResult, retrying a failed write', () {
    test('retries a LogbookFailed write with backoff until it succeeds, '
        'without ever throwing', () async {
      final sleeps = <Duration>[];
      final logbook = _ScriptedLogbook([
        _id('decision'), // writeDecision's own send
        const LogbookFailed('socket unreachable'),
        const LogbookFailed('socket unreachable'),
        _id('result'), // the retry that finally lands
      ]);
      final airlock = Airlock(
        logbook,
        entryOn: (trajectory, entry) async => Ran((kind: 'kind', body: 'body')),
        sleep: (duration) async => sleeps.add(duration),
      );

      await airlock.writeDecision(_decision);
      await airlock.writeResult(_decision, const Ran('ok'), resultAsJson: 'ok');

      expect(logbook.calls, 4);
      expect(sleeps.length, 2);
      expect(sleeps[1] > sleeps[0], isTrue, reason: 'backoff should grow');
    });

    test('a LogbookRefused write is never retried — these bytes will never go '
        'in, so it propagates at once', () async {
      final sleeps = <Duration>[];
      final logbook = _ScriptedLogbook([
        _id('decision'),
        const LogbookRefused(
          RefusedWithoutDetail(RefusalWithoutDetail.tooLarge),
        ),
      ]);
      final airlock = Airlock(
        logbook,
        entryOn: (trajectory, entry) async => Ran((kind: 'kind', body: 'body')),
        sleep: (duration) async => sleeps.add(duration),
      );

      await airlock.writeDecision(_decision);

      await expectLater(
        airlock.writeResult(_decision, const Ran('ok'), resultAsJson: 'ok'),
        throwsA(isA<LogbookRefused>()),
      );
      expect(logbook.calls, 2);
      expect(sleeps, isEmpty);
    });
  });

  group('Airlock.writeDecision, refused', () {
    Airlock airlockAnswering(Object answer) => Airlock(
      _ScriptedLogbook([answer]),
      entryOn: (trajectory, entry) async => Ran((kind: 'kind', body: 'body')),
    );

    for (final refusal in [
      RefusedDecidedAgain(_id('proposal')),
      RefusedMissionEnded(_id('mission')),
      RefusedTrajectoryClosed(_id('trajectory')),
    ]) {
      test('returns ${refusal.why.split(' ').first} rather than throwing: '
          'no decision on this proposal can ever be kept', () async {
        final returned = await airlockAnswering(LogbookRefused(refusal))
            .writeDecision(_decision);
        expect(returned, refusal);
      });
    }

    test('throws any other refusal: it is wrong for every proposal, not '
        'just this one', () async {
      await expectLater(
        airlockAnswering(
          const LogbookRefused(
            RefusedWithoutDetail(RefusalWithoutDetail.notOwner),
          ),
        ).writeDecision(_decision),
        throwsA(isA<LogbookRefused>()),
      );
    });
  });
}
