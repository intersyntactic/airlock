import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:is_airlock/is_airlock.dart';
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_logbook_format/is_logbook_format.dart'
    show
        RefusalWithoutDetail,
        RefusedDecidedAgain,
        RefusedMissionEnded,
        RefusedTrajectoryClosed,
        RefusedUnknown,
        RefusedWithoutDetail;
import 'package:is_shapes/is_shapes.dart' show EntryId;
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

/// A [_ScriptedLogbook] that also keeps every entry it was asked to send.
final class _RecordingLogbook extends _ScriptedLogbook {
  _RecordingLogbook(super._script);

  final sent = <({String kind, Uint8List body, ObjectId? previous})>[];

  @override
  Future<ObjectId> send(String kind, Uint8List body, {ObjectId? previous}) {
    sent.add((kind: kind, body: body, previous: previous));
    return super.send(kind, body, previous: previous);
  }
}

ObjectId _id(String seed) => ObjectId.of(Uint8List.fromList(seed.codeUnits));

Never _unexpected(Reach _) => throw StateError('only a read is proposed here');

/// A refused read, decided the one way a decision is made: [writeResult]
/// only needs a decision [Airlock.writeDecision] already wrote.
final _storedRequest = Uint8List.fromList(
  utf8.encode(
    '${ActionProposedByAgentLoop.kind}\n-\n'
    '${jsonEncode({
      'program': 'read',
      'place': [0, 0, 0],
      'input': 'notes.txt',
    })}',
  ),
);

final _record = (
  id: fakeTrajectoryId(Uint8List.fromList('trajectory'.codeUnits)),
  suit: Suit.parse('suit-1')!,
  reply: null,
);

AirlockDecisionOnAction _decided({
  ReadRuling ruling = const Refuse(RefusedByRules('test')),
}) {
  return switch (ProposalToDecide.read(_storedRequest, _record)) {
    final ProposalToDecide proposal => proposal.decided(
      validUntil: DateTime.utc(2100),
      blocked: const <BlockingEntry>{},
      modelDriverOf: (_) => null,
      onRead: (_) => ruling,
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

    test(
      'a refusal of every result is never retried, and propagates at once',
      () async {
        final sleeps = <Duration>[];
        final logbook = _ScriptedLogbook([
          _id('decision'),
          const LogbookRefused(
            RefusedWithoutDetail(RefusalWithoutDetail.notOwner),
          ),
        ]);
        final airlock = Airlock(
          logbook,
          entryOn: (trajectory, entry) async =>
              Ran((kind: 'kind', body: 'body')),
          sleep: (duration) async => sleeps.add(duration),
        );

        await airlock.writeDecision(_decision);

        await expectLater(
          airlock.writeResult(_decision, const Ran('ok'), resultAsJson: 'ok'),
          throwsA(isA<LogbookRefused>()),
        );
        expect(logbook.calls, 2);
        expect(sleeps, isEmpty);
      },
    );

    test('a result too large to keep is answered by a small outcome in its '
        'place, extending the same decision', () async {
      final logbook = _RecordingLogbook([
        _id('decision'),
        const LogbookRefused(
          RefusedWithoutDetail(RefusalWithoutDetail.tooLarge),
        ),
        _id('small outcome'),
      ]);
      final decision = _decided(ruling: const GrantRead(by: null));
      final airlock = Airlock(
        logbook,
        entryOn: (trajectory, entry) async => Ran((kind: 'kind', body: 'body')),
      );

      await airlock.writeDecision(decision);
      final kept = await airlock.writeResult(
        decision,
        const Ran('a very large file'),
        resultAsJson: 'a very large file',
      );

      expect(kept, isFalse, reason: 'the result itself was not kept');
      expect(logbook.sent, hasLength(3));
      final instead = logbook.sent.last;
      expect(instead.previous, _id('decision'));
      final outcome = readOutcomeOfProposedAction(utf8.decode(instead.body));
      expect(
        Program.read.outcomeFromJson(outcome!.result),
        isA<StoppedPartway<Object?>>(),
        reason: 'an allow ran, so whether it did anything is unknown',
      );
    });

    test('returns false when another outcome answered first', () async {
      final logbook = _ScriptedLogbook([
        _id('decision'),
        LogbookNotTip(_id('decision')),
      ]);
      final airlock = Airlock(
        logbook,
        entryOn: (trajectory, entry) async => Ran((kind: 'kind', body: 'body')),
      );
      await airlock.writeDecision(_decision);
      expect(
        await airlock.writeResult(
          _decision,
          const NothingRan('test'),
          resultAsJson: null,
        ),
        isFalse,
      );
    });
  });

  group('Airlock.writeFileGrant', () {
    test('writes nothing more when another entry already extends the '
        'decision', () async {
      final logbook = _ScriptedLogbook([
        _id('decision'),
        LogbookNotTip(_id('decision')),
      ]);
      final decision = _decided(ruling: const GrantRead(by: null));
      final airlock = Airlock(
        logbook,
        entryOn: (trajectory, entry) async => Ran((kind: 'kind', body: 'body')),
      );
      await airlock.writeDecision(decision);
      await airlock.writeFileGrant(
        decision,
        Suit.parse('suit-1')!,
        ReadFileRequest(RelativePath.parse('notes.txt')!),
      );
      expect(logbook.calls, 2);
    });

    test('a grant too large to keep is answered by an outcome saying nothing '
        'ran, extending the same decision', () async {
      final logbook = _RecordingLogbook([
        _id('decision'),
        const LogbookRefused(
          RefusedWithoutDetail(RefusalWithoutDetail.tooLarge),
        ),
        _id('small outcome'),
      ]);
      final decision = _decided(ruling: const GrantRead(by: null));
      final airlock = Airlock(
        logbook,
        entryOn: (trajectory, entry) async => Ran((kind: 'kind', body: 'body')),
      );

      await airlock.writeDecision(decision);
      await airlock.writeFileGrant(
        decision,
        Suit.parse('suit-1')!,
        switch (decision.decision) {
          AllowedRead(:final path) => ReadFileRequest(path),
          final other => fail('not an allowed read: $other'),
        },
      );

      expect(logbook.sent, hasLength(3));
      final instead = logbook.sent.last;
      expect(instead.kind, outcomeOfProposedActionKind);
      expect(instead.previous, _id('decision'));
      final outcome = readOutcomeOfProposedAction(utf8.decode(instead.body));
      expect(Program.read.outcomeFromJson(outcome!.result), isA<NothingRan>());
    });

    test('a grant whose write failed is sent again until it lands', () async {
      final sleeps = <Duration>[];
      final logbook = _RecordingLogbook([
        _id('decision'),
        const LogbookFailed('socket unreachable'),
        _id('grant'),
      ]);
      final decision = _decided(ruling: const GrantRead(by: null));
      final airlock = Airlock(
        logbook,
        entryOn: (trajectory, entry) async => Ran((kind: 'kind', body: 'body')),
        sleep: (duration) async => sleeps.add(duration),
      );

      await airlock.writeDecision(decision);
      await airlock.writeFileGrant(
        decision,
        Suit.parse('suit-1')!,
        switch (decision.decision) {
          AllowedRead(:final path) => ReadFileRequest(path),
          final other => fail('not an allowed read: $other'),
        },
      );

      expect(sleeps, hasLength(1));
      expect(logbook.sent, hasLength(3));
      expect(logbook.sent.last.kind, fileRequestGrantedKind);
      expect(logbook.sent.last.previous, _id('decision'));
    });

    test('a grant whose allow expires during a retry\'s backoff is answered '
        'NothingRan instead of sent again', () async {
      final sleeps = <Duration>[];
      final logbook = _RecordingLogbook([
        _id('decision'),
        const LogbookFailed('socket unreachable'),
        _id('small outcome'),
      ]);
      final decision = _decided(ruling: const GrantRead(by: null));
      // Before the allow's validUntil, which _decided puts in 2100, until
      // the backoff passes it.
      var clock = DateTime.utc(2099);
      final airlock = Airlock(
        logbook,
        entryOn: (trajectory, entry) async => Ran((kind: 'kind', body: 'body')),
        sleep: (duration) async {
          sleeps.add(duration);
          clock = DateTime.utc(2101);
        },
        now: () => clock,
      );

      await airlock.writeDecision(decision);
      await airlock.writeFileGrant(
        decision,
        Suit.parse('suit-1')!,
        switch (decision.decision) {
          AllowedRead(:final path) => ReadFileRequest(path),
          final other => fail('not an allowed read: $other'),
        },
      );

      expect(sleeps, hasLength(1));
      expect(logbook.sent, hasLength(3));
      final instead = logbook.sent.last;
      expect(instead.kind, outcomeOfProposedActionKind);
      expect(instead.previous, _id('decision'));
      final outcome = readOutcomeOfProposedAction(utf8.decode(instead.body));
      expect(Program.read.outcomeFromJson(outcome!.result), isA<NothingRan>());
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
      (
        const RefusedWithoutDetail(RefusalWithoutDetail.parentUnowned),
        DecisionNotKept.noTrajectory,
      ),
      (
        const RefusedWithoutDetail(RefusalWithoutDetail.tooLarge),
        DecisionNotKept.bytesRefused,
      ),
    ]) {
      test('returns ${notKept.name} for ${refusal.why.split(' ').first} '
          'rather than throwing', () async {
        final returned = await airlockAnswering(LogbookRefused(refusal))
            .writeDecision(_decision);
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

    test('returns false at once when another outcome landed first', () async {
      final logbook = _ScriptedLogbook([LogbookNotTip(_id('decision'))]);
      final answered =
          await Airlock(
            logbook,
            entryOn: (trajectory, entry) async =>
                Ran((kind: 'kind', body: 'body')),
            sleep: (duration) async {},
          ).writeOutcomeExtending(
            proposed: EntryId.parse(_id('proposal').hex)!,
            extending: _id('decision'),
            result: const NothingRan('test'),
          );
      expect(answered, isFalse);
      expect(logbook.calls, 1);
    });

    test(
      'throws a refusal of every outcome, never reading it as answered: '
      'the loop would wait either way, and a stopped service says why',
      () async {
        final logbook = _ScriptedLogbook([
          const LogbookRefused(
            RefusedWithoutDetail(RefusalWithoutDetail.notOwner),
          ),
        ]);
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
          throwsA(isA<LogbookRefused>()),
        );
        expect(logbook.calls, 1);
      },
    );
  });

  group('Airlock.writeRefusal', () {
    test(
      'writes no outcome when the entry was already decided elsewhere',
      () async {
        final logbook = _ScriptedLogbook([
          LogbookRefused(RefusedDecidedAgain(_id('proposal'))),
        ]);
        final proposal = switch (ProposalToDecide.read(
          _storedRequest,
          _record,
        )) {
          final ProposalToDecide proposal => proposal,
          NotAProposalToDecide(:final why) => throw StateError(why),
        };
        await Airlock(
          logbook,
          entryOn: (trajectory, entry) async =>
              Ran((kind: 'kind', body: 'body')),
        ).writeRefusal(proposal.refusedAsDecidingFailed());
        expect(logbook.calls, 1);
      },
    );

    test('sends a deny whose write failed again until it lands, then its '
        'outcome', () async {
      final sleeps = <Duration>[];
      final logbook = _RecordingLogbook([
        const LogbookFailed('socket unreachable'),
        _id('deny'),
        _id('outcome'),
      ]);
      final proposal = switch (ProposalToDecide.read(_storedRequest, _record)) {
        final ProposalToDecide proposal => proposal,
        NotAProposalToDecide(:final why) => throw StateError(why),
      };
      await Airlock(
        logbook,
        entryOn: (trajectory, entry) async => Ran((kind: 'kind', body: 'body')),
        sleep: (duration) async => sleeps.add(duration),
      ).writeRefusal(proposal.refusedAsDecidingFailed());

      expect(sleeps, hasLength(1));
      expect(logbook.sent, hasLength(3));
      expect(logbook.sent.last.kind, outcomeOfProposedActionKind);
      expect(logbook.sent.last.previous, _id('deny'));
    });
  });

  group('LogbookRefused.reach', () {
    test('places the refusals each write answers differently', () {
      expect(
        LogbookRefused(RefusedDecidedAgain(_id('p'))).reach,
        RefusalReach.answeredElsewhere,
      );
      expect(
        const LogbookRefused(
          RefusedWithoutDetail(RefusalWithoutDetail.parentUnowned),
        ).reach,
        RefusalReach.noTrajectory,
      );
      expect(
        const LogbookRefused(
          RefusedWithoutDetail(RefusalWithoutDetail.tooLarge),
        ).reach,
        RefusalReach.theseBytes,
      );
      expect(
        const LogbookRefused(
          RefusedWithoutDetail(RefusalWithoutDetail.kindMayNotFollow),
        ).reach,
        RefusalReach.everyWriteLikeIt,
      );
      expect(
        LogbookRefused(RefusedUnknown(_id('parent'))).reach,
        RefusalReach.everyWriteLikeIt,
        reason: 'different bytes cannot name an entry the logbook lacks',
      );
    });
  });

  group('Airlock.writeDecision, retrying a failed write', () {
    test('retries a LogbookFailed write until it lands, and records it for '
        'the result to extend', () async {
      final sleeps = <Duration>[];
      final logbook = _RecordingLogbook([
        const LogbookFailed('socket unreachable'),
        _id('decision'),
        _id('result'),
      ]);
      final airlock = Airlock(
        logbook,
        entryOn: (trajectory, entry) async => Ran((kind: 'kind', body: 'body')),
        sleep: (duration) async => sleeps.add(duration),
      );

      expect(await airlock.writeDecision(_decision), isNull);
      await airlock.writeResult(_decision, const Ran('ok'), resultAsJson: 'ok');

      expect(sleeps, hasLength(1));
      expect(logbook.sent[1].kind, AirlockDecisionOnAction.kind);
      expect(logbook.sent[2].previous, _id('decision'));
    });
  });

  group('a stop requested while a write waits to retry', () {
    final allowedRead = _decided(ruling: const GrantRead(by: null));
    // Each retry loop the Airlock has: the decision's, the outcome's, and
    // the file grant's. [answered] is how many sends succeed first.
    final writes =
        <
          ({
            String name,
            int answered,
            Future<Object?> Function(Airlock airlock) write,
          })
        >[
          (
            name: 'writeDecision',
            answered: 0,
            write: (airlock) => airlock.writeDecision(_decision),
          ),
          (
            name: 'writeResult',
            answered: 1,
            write: (airlock) async {
              await airlock.writeDecision(_decision);
              return airlock.writeResult(
                _decision,
                const Ran('ok'),
                resultAsJson: 'ok',
              );
            },
          ),
          (
            name: 'writeFileGrant',
            answered: 1,
            write: (airlock) async {
              await airlock.writeDecision(allowedRead);
              await airlock.writeFileGrant(
                allowedRead,
                Suit.parse('suit-1')!,
                switch (allowedRead.decision) {
                  AllowedRead(:final path) => ReadFileRequest(path),
                  final other => fail('not an allowed read: $other'),
                },
              );
              return null;
            },
          ),
        ];

    for (final (:name, :answered, :write) in writes) {
      test(
        '$name gives up its backoff and throws, sending nothing more',
        () async {
          final logbook = _DarkAfter(answered);
          final asleep = Completer<void>();
          final stop = Completer<void>();
          final airlock = Airlock(
            logbook,
            entryOn: (trajectory, entry) async =>
                Ran((kind: 'kind', body: 'body')),
            // A backoff that never ends: only the stop can end the wait.
            sleep: (duration) {
              if (!asleep.isCompleted) asleep.complete();
              return Completer<void>().future;
            },
            stopRequested: stop.future,
          );

          final writing = write(airlock);
          await asleep.future;
          stop.complete();

          await expectLater(
            writing,
            throwsA(isA<StoppedBeforeTheLogbookAnswered>()),
          );
          expect(logbook.calls, answered + 1);
        },
      );

      test('$name, failing after the stop, throws without waiting', () async {
        final logbook = _DarkAfter(answered);
        final stop = Completer<void>()..complete();
        final airlock = Airlock(
          logbook,
          entryOn: (trajectory, entry) async =>
              Ran((kind: 'kind', body: 'body')),
          // Throws rather than returning, so a write that waits anyway
          // fails here instead of retrying forever.
          sleep: (duration) => throw StateError('waited after the stop'),
          stopRequested: stop.future,
        );
        await stop.future;

        await expectLater(
          write(airlock),
          throwsA(isA<StoppedBeforeTheLogbookAnswered>()),
        );
        expect(
          logbook.calls,
          answered + 1,
          reason: 'a write already in hand is still sent once',
        );
      });
    }
  });
}

/// A [SendsToTheLogbook] that keeps the first [_answered] entries, then
/// fails every write after them, as a logbook that went dark would.
final class _DarkAfter implements SendsToTheLogbook {
  _DarkAfter(this._answered);

  final int _answered;
  var calls = 0;

  @override
  Future<ObjectId> send(
    String kind,
    Uint8List body, {
    ObjectId? previous,
  }) async {
    calls++;
    if (calls <= _answered) return _id('kept $calls');
    throw const LogbookFailed('socket unreachable');
  }
}
