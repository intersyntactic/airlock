import 'package:is_account_vocabulary/is_account_vocabulary.dart' show Account;
import 'package:is_flight_director_service/is_flight_director_service.dart';
import 'package:test/test.dart';

Account _account(String name) => Account.parse(name)!;

void main() {
  group('modelDriversNamedByAccount', () {
    test("names each account's model driver by its user", () {
      final drivers = modelDriversNamedByAccount(
        '{"nick-claude-team": "claude-a", "cam-chatgpt": "chatgpt-b"}',
      );

      expect(
        drivers.keys,
        unorderedEquals([
          _account('nick-claude-team'),
          _account('cam-chatgpt'),
        ]),
      );
      expect(drivers[_account('nick-claude-team')]!.name.name, 'claude-a');
      expect(drivers[_account('cam-chatgpt')]!.name.name, 'chatgpt-b');
    });

    test('refuses a key that is not an account name', () {
      expect(
        () => modelDriversNamedByAccount('{"NOT VALID": "claude-a"}'),
        throwsFormatException,
      );
    });

    test('refuses a value that is not a string', () {
      expect(
        () => modelDriversNamedByAccount(
          '{"nick-claude-team": {"socket": "/run/a.sock", "user": "claude-a"}}',
        ),
        throwsFormatException,
      );
    });

    test('refuses a user that is not a driver name', () {
      expect(
        () => modelDriversNamedByAccount('{"nick-claude-team": "has space"}'),
        throwsFormatException,
      );
    });

    test('refuses a user that names the web driver', () {
      expect(
        () => modelDriversNamedByAccount('{"nick-claude-team": "web-driver"}'),
        throwsFormatException,
      );
    });
  });
}
