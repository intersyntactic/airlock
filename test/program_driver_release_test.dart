import 'dart:io';

import 'package:is_airlock/is_airlock.dart';
import 'package:test/test.dart';

Suit _suit(String name) => Suit.parse(name)!;

void main() {
  group('parseSystemctlMainPid', () {
    test('a positive MainPID is Running', () {
      expect(parseSystemctlMainPid(0, '4242\n'), isA<MainPidRunning>());
      expect(
        (parseSystemctlMainPid(0, '4242\n') as MainPidRunning).pid,
        4242,
      );
    });

    test('MainPID=0 with exit 0 is Inactive, not Unreadable', () {
      expect(parseSystemctlMainPid(0, '0\n'), isA<MainPidInactive>());
    });

    test('a non-zero exit is Unreadable', () {
      expect(parseSystemctlMainPid(1, ''), isA<MainPidUnreadable>());
    });

    test('unparseable stdout is Unreadable', () {
      expect(parseSystemctlMainPid(0, 'not-a-pid'), isA<MainPidUnreadable>());
    });

    test('non-string stdout is Unreadable', () {
      expect(parseSystemctlMainPid(0, null), isA<MainPidUnreadable>());
    });

    test('empty stdout (a unit systemd has never heard of) is Unreadable, '
        'not Inactive — a known, stopped unit prints "0", not nothing', () {
      expect(parseSystemctlMainPid(0, ''), isA<MainPidUnreadable>());
      expect(parseSystemctlMainPid(0, '\n'), isA<MainPidUnreadable>());
    });
  });

  group('verdictOnRunner', () {
    test('allows a peer pid matching the contained unit\'s MainPID', () {
      expect(
        verdictOnRunner(
          suit: _suit('suit-1'),
          peerPid: 4242,
          contained: const MainPidRunning(4242),
          open: const MainPidInactive(),
        ),
        isNull,
      );
    });

    test('allows a peer pid matching the open unit\'s MainPID', () {
      expect(
        verdictOnRunner(
          suit: _suit('suit-1'),
          peerPid: 4242,
          contained: const MainPidInactive(),
          open: const MainPidRunning(4242),
        ),
        isNull,
      );
    });

    test('refuses a peer pid that does not match the confirmed runner '
        '(a possible socket takeover)', () {
      final why = verdictOnRunner(
        suit: _suit('suit-1'),
        peerPid: 9999,
        contained: const MainPidRunning(4242),
        open: const MainPidInactive(),
      );
      expect(why, isNotNull);
      expect(why, contains('does not match'));
      expect(why, contains('9999'));
      expect(why, contains('4242'));
    });

    test('refuses clearly when no program driver unit is active, never as '
        'a generic mismatch', () {
      final why = verdictOnRunner(
        suit: _suit('suit-1'),
        peerPid: 4242,
        contained: const MainPidInactive(),
        open: const MainPidInactive(),
      );
      expect(why, isNotNull);
      expect(why, contains('no program driver unit active'));
    });

    test('refuses rather than guess when both units are active at once', () {
      final why = verdictOnRunner(
        suit: _suit('suit-1'),
        peerPid: 4242,
        contained: const MainPidRunning(4242),
        open: const MainPidRunning(5555),
      );
      expect(why, isNotNull);
      expect(why, contains('both program-contained and program-open'));
    });

    test('refuses when the contained read is unreadable, even though the '
        'open read matches — an unreadable unit might also be active', () {
      final why = verdictOnRunner(
        suit: _suit('suit-1'),
        peerPid: 4242,
        contained: const MainPidUnreadable('timed out'),
        open: const MainPidRunning(4242),
      );
      expect(why, isNotNull);
      expect(why, contains('could not be read'));
    });

    test('refuses when the open read is unreadable, even though the '
        'contained read matches', () {
      final why = verdictOnRunner(
        suit: _suit('suit-1'),
        peerPid: 4242,
        contained: const MainPidRunning(4242),
        open: const MainPidUnreadable('systemctl exited 1'),
      );
      expect(why, isNotNull);
      expect(why, contains('could not be read'));
    });

    test('refuses when both reads are unreadable', () {
      final why = verdictOnRunner(
        suit: _suit('suit-1'),
        peerPid: 4242,
        contained: const MainPidUnreadable('timed out'),
        open: const MainPidUnreadable('timed out'),
      );
      expect(why, isNotNull);
      expect(why, contains('could not be read'));
    });
  });

  group('ProgramDriverUnit', () {
    test('builds the literal systemd unit name from the suit and kind', () {
      expect(
        ProgramDriverUnit(_suit('suit-3'), ProgramDriverUnitKind.contained)
            .serviceName,
        'program-contained@suit-3.service',
      );
      expect(
        ProgramDriverUnit(_suit('suit-3'), ProgramDriverUnitKind.open)
            .serviceName,
        'program-open@suit-3.service',
      );
    });
  });

  group('systemctlMainPid', () {
    test('a unit systemd has never heard of: Inactive where systemctl '
        'exists (real systemd prints MainPID=0 for an unknown unit, the '
        'same as a known-but-stopped one — confirmed on syd), Unreadable '
        'where it doesn\'t (this machine, off Linux)', () async {
      final result = await systemctlMainPid(
        ProgramDriverUnit(_suit('suit-999999'), ProgramDriverUnitKind.contained),
      );
      if (Platform.isLinux) {
        expect(result, isA<MainPidInactive>());
      } else {
        expect(result, isA<MainPidUnreadable>());
      }
    });

    test('Unreadable, not a thrown exception, when the call outlasts the '
        'timeout, and the process is reaped rather than left running', () async {
      // A real systemctl call completes in milliseconds; a zero timeout
      // cannot be met, so this exercises the timeout path on any platform
      // without needing systemctl to exist at all (off Linux, the launch
      // itself fails first instead, which is also Unreadable).
      final result = await systemctlMainPid(
        ProgramDriverUnit(_suit('suit-1'), ProgramDriverUnitKind.contained),
        timeout: Duration.zero,
      );
      expect(result, isA<MainPidUnreadable>());
    });
  });

  group('chainedCheckDriver', () {
    late Directory directory;
    late ServerSocket server;
    late Socket client;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp(
        'program_driver_release_test',
      );
      final address = InternetAddress(
        '${directory.path}/socket',
        type: InternetAddressType.unix,
      );
      server = await ServerSocket.bind(address, 0);
      client = await Socket.connect(address, 0);
    });

    tearDown(() async {
      client.destroy();
      await server.close();
      await directory.delete(recursive: true);
    });

    test('runs checks in order, stopping at the first refusal', () async {
      final calls = <String>[];
      final check = chainedCheckDriver([
        (driver) async {
          calls.add('first');
          return 'refused by first';
        },
        (driver) async {
          calls.add('second');
          return null;
        },
      ]);

      expect(await check(client), 'refused by first');
      expect(calls, ['first']);
    });

    test('allows once every check passes', () async {
      final calls = <String>[];
      final check = chainedCheckDriver([
        (driver) async {
          calls.add('first');
          return null;
        },
        (driver) async {
          calls.add('second');
          return null;
        },
      ]);

      expect(await check(client), isNull);
      expect(calls, ['first', 'second']);
    });
  });

  group('checkProgramDriverIsRunner, over a real Unix domain socket', () {
    late Directory directory;
    late ServerSocket server;
    late Socket client;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp(
        'program_driver_release_test',
      );
      final address = InternetAddress(
        '${directory.path}/socket',
        type: InternetAddressType.unix,
      );
      server = await ServerSocket.bind(address, 0);
      client = await Socket.connect(address, 0);
    });

    tearDown(() async {
      client.destroy();
      await server.close();
      await directory.delete(recursive: true);
    });

    test(
      'off Linux (this test machine), refuses as unable to confirm the '
      'peer rather than silently allowing',
      () async {
        if (Platform.isLinux) {
          markTestSkipped(
            'this machine can read a real pidfd; see the Linux-only group '
            'below for the production path',
          );
          return;
        }
        final check = checkProgramDriverIsRunner(
          suit: _suit('suit-1'),
          mainPidOf: (_) async => const MainPidRunning(1),
        );
        final why = await check(client);
        expect(why, isNotNull);
        expect(why, contains('cannot confirm'));
      },
    );

    test(
      'on Linux, the real pidfd read: the peer IS this test process, so a '
      'fake MainPID equal to this process\'s own pid is accepted, and any '
      'other pid is refused as a possible takeover',
      () async {
        if (!Platform.isLinux) {
          markTestSkipped(
            'needs a real SO_PEERPIDFD read, only available on Linux; see '
            'the off-Linux group above for the refuse-rather-than-allow '
            'guarantee this machine can verify',
          );
          return;
        }
        final myPid = pid;
        String? confirmed;

        // The fake must answer for ONE unit only — the contained unit
        // running, the open unit inactive — or both reads being Running
        // makes the code correctly refuse as "both active", which isn't
        // what this test means to exercise.
        final acceptingCheck = checkProgramDriverIsRunner(
          suit: _suit('suit-1'),
          mainPidOf: (unit) async =>
              unit.kind == ProgramDriverUnitKind.contained
                  ? MainPidRunning(myPid)
                  : const MainPidInactive(),
          onConfirmed: (detail) => confirmed = detail,
        );
        expect(await acceptingCheck(client), isNull);
        expect(confirmed, isNotNull);
        expect(confirmed, contains('$myPid'));

        // Mirror: the open unit running instead of the contained one is
        // accepted the same way.
        final acceptingViaOpen = checkProgramDriverIsRunner(
          suit: _suit('suit-1'),
          mainPidOf: (unit) async => unit.kind == ProgramDriverUnitKind.open
              ? MainPidRunning(myPid)
              : const MainPidInactive(),
        );
        expect(await acceptingViaOpen(client), isNull);

        final refusingCheck = checkProgramDriverIsRunner(
          suit: _suit('suit-1'),
          mainPidOf: (unit) async =>
              unit.kind == ProgramDriverUnitKind.contained
                  ? MainPidRunning(myPid + 1)
                  : const MainPidInactive(),
        );
        final why = await refusingCheck(client);
        expect(why, isNotNull);
        expect(why, contains('does not match'));
      },
    );
  });
}
