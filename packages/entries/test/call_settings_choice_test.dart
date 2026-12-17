import 'dart:convert';

import 'package:is_account_vocabulary/is_account_vocabulary.dart' show Account;
import 'package:checked_json/checked_json.dart';
import 'package:is_flight_director_entries/is_flight_director_entries.dart';
import 'package:is_flight_rules/is_flight_rules.dart'
    show
        ChoiceRefusal,
        ChooserIsOnNoList,
        NoRowLetsPersonChoose,
        NoRulesEntry,
        UnreadableRules;
import 'package:is_model_vocabulary/is_model_vocabulary.dart'
    show Effort, ModelAndAccount, ModelName;
import 'package:is_node_vocabulary/is_node_vocabulary.dart';
import 'package:is_node_vocabulary/testing.dart';
import 'package:test/test.dart';

import 'fixtures.dart' show idOf, rules, sonnet;

/// [json] as the logbook would hold it and give it back: JSON text.
JsonObject throughText(Object? json) => JsonObject.decode(jsonEncode(json));

final everyoneSonnet = RuleName.parse('everyone-sonnet')!;
final opus = ModelAndAccount(
  account: Account.parse('nick-claude-team')!,
  model: ModelName.parse('claude-opus-5-5')!,
);
final choiceDecision = fixtureEntryId('an allowed choice');
final allowedChoice = FlightDirectorAllowedCallSettingsChoice(
  trajectoryId: idOf('started root'),
  choice: fixtureEntryId('a settings choice'),
  chooser: ActorId.parse('teams:t/hart')!,
  person: PersonName.parse('hart')!,
  row: everyoneSonnet,
  rules: rules,
  settings: opus,
  effortChosen: Effort.high,
);

void main() {
  test('an allowed settings choice reads back as it was written, strictly', () {
    final json = throughText(allowedChoice.toJson());
    final back = FlightDirectorAllowedCallSettingsChoice.fromJson(json);
    expect(jsonEncode(back.toJson()), jsonEncode(allowedChoice.toJson()));
    expect(back.effortChosen, Effort.high);
    expect(back.person, PersonName.parse('hart'));
    String? whyNot(String key, Object? value) {
      try {
        FlightDirectorAllowedCallSettingsChoice.fromJson(
          throughText({...json.asUncheckedMap(), key: value}),
        );
        return null;
      } on FormatException catch (e) {
        return e.message;
      }
    }

    for (final (key, value, said) in [
      ('effortChosen', null, 'allowedChoice.effortChosen'),
      ('effortChosen', 'HIGH', 'allowedChoice.effortChosen: not an effort'),
      ('chooser', 'no colon', 'allowedChoice.chooser: not an actor'),
      ('row', '', 'allowedChoice.row: not a rule name'),
      ('settings', {'model': 'claude-opus-5-5'}, 'allowedChoice.settings'),
      ('extra', 1, 'allowedChoice: carries a key not expected here'),
    ]) {
      expect(whyNot(key, value), startsWith(said), reason: '$key: $value');
    }
  });

  test('a refused settings choice reads back as it was written, in each '
      'case', () {
    for (final reason in <ChoiceRefusal>[
      ChooserIsOnNoList(rules: rules),
      NoRowLetsPersonChoose(PersonName.parse('hart')!, rules: rules),
      const NoRulesEntry(),
      UnreadableRules(entry: rules),
    ]) {
      final refused = FlightDirectorRefusedCallSettingsChoice(
        trajectoryId: idOf('started root'),
        choice: fixtureEntryId('a settings choice'),
        chooser: ActorId.parse('teams:t/hart')!,
        reason: reason,
      );
      final back = FlightDirectorRefusedCallSettingsChoice.fromJson(
        throughText(refused.toJson()),
      );
      expect(jsonEncode(back.toJson()), jsonEncode(refused.toJson()));
      expect(back.reason.runtimeType, reason.runtimeType);
      expect(back.reason.why, reason.why);
    }
  });

  test('a withdrawn settings choice reads back as it was written, '
      'strictly', () {
    final withdrew = FlightDirectorWithdrewCallSettingsChoice(
      trajectoryId: idOf('started root'),
      withdrawn: choiceDecision,
      rules: rules,
      settings: sonnet,
    );
    final json = throughText(withdrew.toJson());
    final back = FlightDirectorWithdrewCallSettingsChoice.fromJson(json);
    expect(jsonEncode(back.toJson()), jsonEncode(withdrew.toJson()));
    expect(back.withdrawn, choiceDecision);
    String? whyNot(String key, Object? value) {
      try {
        FlightDirectorWithdrewCallSettingsChoice.fromJson(
          throughText({...json.asUncheckedMap(), key: value}),
        );
        return null;
      } on FormatException catch (e) {
        return e.message;
      }
    }

    for (final (key, value, said) in [
      ('withdrawn', 'not hex', 'withdrewChoice.withdrawn: not an entry id'),
      ('rules', null, 'withdrewChoice.rules'),
      ('trajectory', '', 'withdrewChoice.trajectory: not a trajectory'),
      ('settings', {'model': 'claude-opus-5-5'}, 'withdrewChoice.settings'),
      ('extra', 1, 'withdrewChoice: carries a key not expected here'),
    ]) {
      expect(whyNot(key, value), startsWith(said), reason: '$key: $value');
    }
  });

  test('a malformed refused settings choice is refused, naming the part', () {
    final json = throughText(
      FlightDirectorRefusedCallSettingsChoice(
        trajectoryId: idOf('started root'),
        choice: fixtureEntryId('a settings choice'),
        chooser: ActorId.parse('teams:t/hart')!,
        reason: NoRowLetsPersonChoose(PersonName.parse('hart')!, rules: rules),
      ).toJson(),
    );
    String? whyNot(String key, Object? value) {
      try {
        FlightDirectorRefusedCallSettingsChoice.fromJson(
          throughText({...json.asUncheckedMap(), key: value}),
        );
        return null;
      } on FormatException catch (e) {
        return e.message;
      }
    }

    for (final (key, value, said) in [
      ('chooser', 'no colon', 'refusedChoice.chooser: not an actor'),
      ('choice', 'not hex', 'refusedChoice.choice: not an entry id'),
      ('reason', 'noRowLetsPersonChoose', 'refusedChoice.reason: not a case'),
      (
        'reason',
        {'noRulesEntry': <String, Object?>{}},
        'refusedChoice.reason.noRulesEntry',
      ),
      (
        'reason',
        {'noRowCovers': <String, Object?>{}},
        'refusedChoice.reason: not a case',
      ),
      (
        'reason',
        {
          'noRowLetsPersonChoose': {'person': '', 'rules': rules.hex},
        },
        'refusedChoice.reason.noRowLetsPersonChoose.person: not a person',
      ),
      (
        'reason',
        {
          'chooserIsOnNoList': {'rules': rules.hex, 'extra': 1},
        },
        'refusedChoice.reason.chooserIsOnNoList: carries a key not expected here',
      ),
      ('extra', 1, 'refusedChoice: carries a key not expected here'),
      // What was read is never quoted back.
      ('reason', 'marker-SENTINEL', 'refusedChoice.reason: not a case'),
      (
        'reason',
        {'marker-SENTINEL': <String, Object?>{}},
        'refusedChoice.reason: not a case',
      ),
      ('marker-SENTINEL', 1, 'refusedChoice: carries a key not expected here'),
    ]) {
      final why = whyNot(key, value);
      expect(why, startsWith(said), reason: '$key: $value');
      expect(why, isNot(contains('SENTINEL')), reason: '$key: $value');
    }
  });
}
