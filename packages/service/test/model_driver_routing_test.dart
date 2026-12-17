import 'package:is_flight_director_service/is_flight_director_service.dart';
import 'package:test/test.dart';

ModelSignInName _signIn(String name) => ModelSignInName.parse(name)!;

void main() {
  group('modelDriversNamedBySignIn', () {
    test("names each sign-in's model driver by its user", () {
      final drivers = modelDriversNamedBySignIn(
        '{"nick-claude-team": "claude-a", "cam-chatgpt": "chatgpt-b"}',
      );

      expect(
        drivers.keys,
        unorderedEquals([_signIn('nick-claude-team'), _signIn('cam-chatgpt')]),
      );
      expect(drivers[_signIn('nick-claude-team')]!.name.name, 'claude-a');
      expect(drivers[_signIn('cam-chatgpt')]!.name.name, 'chatgpt-b');
    });

    test('refuses a key that is not a sign-in name', () {
      expect(
        () => modelDriversNamedBySignIn('{"NOT VALID": "claude-a"}'),
        throwsFormatException,
      );
    });

    test('refuses a value that is not a string', () {
      expect(
        () => modelDriversNamedBySignIn(
          '{"nick-claude-team": {"socket": "/run/a.sock", "user": "claude-a"}}',
        ),
        throwsFormatException,
      );
    });

    test('refuses a user that is not a driver name', () {
      expect(
        () => modelDriversNamedBySignIn('{"nick-claude-team": "has space"}'),
        throwsFormatException,
      );
    });

    test('refuses a user that names the web driver', () {
      expect(
        () => modelDriversNamedBySignIn('{"nick-claude-team": "web-driver"}'),
        throwsFormatException,
      );
    });
  });
}
