import 'dart:io';

import 'package:is_airlock/is_airlock.dart';
import 'package:test/test.dart';

void main() {
  group('verdictOnRunner', () {
    test('allows a peer pid matching the contained unit\'s MainPID', () {
      expect(
        verdictOnRunner(
          suitName: 'suit-1',
          peerPid: 4242,
          containedMainPid: 4242,
          openMainPid: null,
        ),
        isNull,
      );
    });

    test('allows a peer pid matching the open unit\'s MainPID', () {
      expect(
        verdictOnRunner(
          suitName: 'suit-1',
          peerPid: 4242,
          containedMainPid: null,
          openMainPid: 4242,
        ),
        isNull,
      );
    });

    test('refuses a peer pid that does not match the confirmed runner '
        '(a possible socket takeover)', () {
      final why = verdictOnRunner(
        suitName: 'suit-1',
        peerPid: 9999,
        containedMainPid: 4242,
        openMainPid: null,
      );
      expect(why, isNotNull);
      expect(why, contains('does not match'));
      expect(why, contains('9999'));
      expect(why, contains('4242'));
    });

    test('refuses clearly when no program driver unit is active '
        '(MainPID unreadable or 0), never as a generic mismatch', () {
      final why = verdictOnRunner(
        suitName: 'suit-1',
        peerPid: 4242,
        containedMainPid: null,
        openMainPid: null,
      );
      expect(why, isNotNull);
      expect(why, contains('no program driver unit active'));
    });

    test('refuses rather than guess when both units are active at once', () {
      final why = verdictOnRunner(
        suitName: 'suit-1',
        peerPid: 4242,
        containedMainPid: 4242,
        openMainPid: 5555,
      );
      expect(why, isNotNull);
      expect(why, contains('both program-contained and program-open'));
    });
  });

  group('systemctlMainPid', () {
    test('null for a unit that cannot possibly exist', () {
      expect(
        systemctlMainPid('no-such-unit-program-driver-release-test.service'),
        isNull,
      );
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
            'this machine can read a real pidfd; see verdictOnRunner for '
            'the testable decision logic',
          );
          return;
        }
        final check = checkProgramDriverIsRunner(
          suitName: 'suit-1',
          mainPidOf: (_) => 1,
        );
        final why = await check(client);
        expect(why, isNotNull);
        expect(why, contains('cannot confirm'));
      },
    );
  });
}
