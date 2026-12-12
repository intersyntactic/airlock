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
      validUntil: DateTime.utc(2100),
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

    for (final (refusal, notKept) in [
      (RefusedDecidedAgain(_id('proposal')), DecisionNotKept.decidedElsewhere),
      (RefusedMissionEnded(_id('mission')), DecisionNotKept.missionEnded),
      (
        RefusedTrajectoryClosed(_id('trajectory')),
        DecisionNotKept.trajectoryClosed,
      ),
    ]) {
      test('returns ${notKept.name} for ${refusal.why.split(' ').first} '
          'rather than throwing', () async {
        final returned = await airlockAnswering(
          LogbookRefused(refusal),
        ).writeDecision(_decision);
        expect(returned, notKept);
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

  group('Airlock.writeOutcomeExtending', () {
    test('retries a failed write until it lands: a dark logbook is not an '
        'answer from elsewhere', () async {
      final sleeps = <Duration>[];
      final logbook = _ScriptedLogbook([
        const LogbookFailed('socket unreachable'),
        _id('outcome'),
      ]);
      await Airlock(
        logbook,
        entryOn: (trajectory, entry) async => Ran((kind: 'kind', body: 'body')),
        sleep: (duration) async => sleeps.add(duration),
      ).writeOutcomeExtending(
        proposed: EntryId.parse(_id('proposal').hex)!,
        extending: _id('decision'),
        result: const NothingRan('test'),
      );
      expect(logbook.calls, 2);
      expect(sleeps, hasLength(1));
    });

    test('throws LogbookNotTip at once when another outcome landed first',
        () async {
      final logbook = _ScriptedLogbook([LogbookNotTip(_id('decision'))]);
      await expectLater(
        Airlock(
          logbook,
          entryOn: (trajectory, entry) async =>
              Ran((kind: 'kind', body: 'body')),
          sleep: (duration) async {},
        ).writeOutcomeExtending(
          proposed: EntryId.parse(_id('proposal').hex)!,
          extending: _id('decision'),
          result: const NothingRan('test'),
        ),
        throwsA(isA<LogbookNotTip>()),
      );
      expect(logbook.calls, 1);
    });
  });
}
