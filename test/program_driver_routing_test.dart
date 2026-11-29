import 'dart:io';

import 'package:is_airlock/is_airlock.dart';
import 'package:test/test.dart';

Suit _suit(String name) => Suit.parse(name)!;

void main() {
  group('ProgramDriversBySuit', () {
    test('resolves each suit\'s own user by its own name', () {
      final seen = <String>[];
      final drivers = ProgramDriversBySuit(
        Directory('/run/program'),
        resolveUser: (name) {
          seen.add(name);
          return UserId.parse(1000);
        },
      );

      final driver = drivers.forSuit(_suit('suit-3'));

      expect(driver, isNotNull);
      expect(seen, ['suit-3']);
    });

    test('caches the driver it built for a suit, resolving its user once', () {
      var resolved = 0;
      final drivers = ProgramDriversBySuit(
        Directory('/run/program'),
        resolveUser: (name) {
          resolved++;
          return UserId.parse(1000);
        },
      );

      final first = drivers.forSuit(_suit('suit-1'));
      final second = drivers.forSuit(_suit('suit-1'));

      expect(first, same(second));
      expect(resolved, 1);
    });

    test('gives a different driver for a different suit', () {
      final drivers = ProgramDriversBySuit(
        Directory('/run/program'),
        resolveUser: (_) => UserId.parse(1000),
      );

      final one = drivers.forSuit(_suit('suit-1'));
      final two = drivers.forSuit(_suit('suit-2'));

      expect(one, isNot(same(two)));
    });

    test('is null for a suit whose own OS user cannot be resolved', () {
      final drivers = ProgramDriversBySuit(
        Directory('/run/program'),
        resolveUser: (_) => null,
      );

      expect(drivers.forSuit(_suit('suit-1')), isNull);
    });
  });
}
