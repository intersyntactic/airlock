import 'package:is_flight_director_service/is_flight_director_service.dart';
import 'package:test/test.dart';

ModelSignInName _signIn(String name) => ModelSignInName.parse(name)!;

void main() {
  group('modelDriversBySignIn', () {
    test('reads a sign-in -> {socket, user} map', () {
      final drivers = modelDriversBySignIn(
        '{"nick-claude-team": {"socket": "/run/a.sock", "user": "a"}, '
        '"cam-chatgpt": {"socket": "/run/b.sock", "user": "b"}}',
      );

      expect(drivers, {
        _signIn('nick-claude-team'): (socket: '/run/a.sock', user: 'a'),
        _signIn('cam-chatgpt'): (socket: '/run/b.sock', user: 'b'),
      });
    });

    test('refuses a key that is not a sign-in name', () {
      expect(
        () => modelDriversBySignIn(
          '{"NOT VALID": {"socket": "/run/a.sock", "user": "a"}}',
        ),
        throwsFormatException,
      );
    });

    test('refuses an entry that is not an object', () {
      expect(
        () => modelDriversBySignIn('{"nick-claude-team": "/run/a.sock"}'),
        throwsFormatException,
      );
    });

    test('refuses an entry missing socket or user', () {
      expect(
        () => modelDriversBySignIn(
          '{"nick-claude-team": {"socket": "/run/a.sock"}}',
        ),
        throwsFormatException,
      );
      expect(
        () => modelDriversBySignIn('{"nick-claude-team": {"user": "a"}}'),
        throwsFormatException,
      );
    });
  });

  group('modelDriversNamedBySignIn', () {
    test('names each sign-in\'s model driver by its user', () {
      final drivers = modelDriversNamedBySignIn(
        '{"nick-claude-team": {"socket": "/run/a.sock", "user": "claude-a"}}',
      );

      expect(drivers.keys, [_signIn('nick-claude-team')]);
      expect(drivers[_signIn('nick-claude-team')]!.name.name, 'claude-a');
    });

    test('refuses a user that is not a driver name', () {
      expect(
        () => modelDriversNamedBySignIn(
          '{"nick-claude-team": {"socket": "/run/a.sock", "user": "has space"}}',
        ),
        throwsFormatException,
      );
    });

    test('refuses a user that names the web driver', () {
      expect(
        () => modelDriversNamedBySignIn(
          '{"nick-claude-team": {"socket": "/run/a.sock", "user": "web-driver"}}',
        ),
        throwsFormatException,
      );
    });
  });
}
