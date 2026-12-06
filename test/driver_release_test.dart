import 'dart:io';

import 'package:is_airlock/is_airlock.dart';
import 'package:test/test.dart';

void main() {
  group('userNamedBy', () {
    test('resolves the current user by name, same as `id -un` prints it', () async {
      final result = await Process.run('id', ['-un']);
      final out = result.stdout;
      final name = (out is String ? out : '').trim();
      final expected = await Process.run('id', ['-u']);
      final expectedOut = expected.stdout;
      final uid = int.parse((expectedOut is String ? expectedOut : '').trim());
      expect(userNamedBy(name), UserId.parse(uid));
    });

    test('resolves a numeric uid as itself', () {
      expect(userNamedBy('0'), UserId.parse(0));
    });

    test('null for a name id doesn\'t know', () {
      expect(userNamedBy('no-such-user-driver-release-test'), isNull);
    });

    test('null for a value shaped like a command-line option, never '
        'handed to id as one', () {
      expect(userNamedBy('-u'), isNull);
      expect(userNamedBy('--version'), isNull);
    });
  });

  // DriverRelease's own parsing/matching is tested in is_driver_release_check
  // now; what's left here is airlock's own use of it over a real socket.

  group('checkDriverRelease, over a real Unix domain socket', () {
    late Directory directory;
    late ServerSocket server;
    late Socket client;
    late UserId me;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp(
        'driver_release_test',
      );
      final address = InternetAddress(
        '${directory.path}/socket',
        type: InternetAddressType.unix,
      );
      server = await ServerSocket.bind(address, 0);
      client = await Socket.connect(address, 0);
      final result = await Process.run('id', ['-u']);
      final out = result.stdout;
      me = UserId.parse(
        int.parse((out is String ? out : '').trim()),
      )!;
    });

    tearDown(() async {
      client.destroy();
      await server.close();
      await directory.delete(recursive: true);
    });

    test('allows the expected user through when no release is expected', () async {
      final check = checkDriverRelease(expectedUser: me);
      expect(await check(client), isNull);
    });

    test('refuses a user that is not the expected one', () async {
      final notMe = UserId.parse(me.number == 0 ? 1 : 0)!;
      final check = checkDriverRelease(expectedUser: notMe);
      expect(await check(client), isNotNull);
    });

    test(
      'refuses when a release is expected but this machine can\'t read '
      'one (off Linux, or no per-release slice)',
      () async {
        final check = checkDriverRelease(
          expectedUser: me,
          expected: DriverRelease.parseExpected('${'a' * 40}-${'b' * 12}'),
        );
        if (Platform.isLinux) {
          markTestSkipped(
            'this machine can read a real release; see driverReleaseOf',
          );
          return;
        }
        expect(await check(client), isNotNull);
      },
    );
  });

  group('driverReleaseOf off Linux (this test machine)', () {
    test('is Unsupported, never a release', () async {
      final directory = await Directory.systemTemp.createTemp(
        'driver_release_test',
      );
      addTearDown(() => directory.delete(recursive: true));
      final address = InternetAddress(
        '${directory.path}/socket',
        type: InternetAddressType.unix,
      );
      final server = await ServerSocket.bind(address, 0);
      final client = await Socket.connect(address, 0);
      addTearDown(() async {
        client.destroy();
        await server.close();
      });
      if (Platform.isLinux) {
        markTestSkipped('driverReleaseOf reads a real release on Linux');
        return;
      }
      expect(driverReleaseOf(client), isA<Unsupported>());
    });
  });
}
