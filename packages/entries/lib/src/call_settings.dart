part of 'entries.dart';

// Call settings bind: the account, model and effort a model call goes out
// as are the flight director's to grant, from the person's newest allowed choice or
// the rules' starting model, never from the proposal. The flight director sends
// exactly the effort chosen and never fills one in, so a call under the
// starting model, which names none, goes at the model's own default.

/// What an allowed model call goes out as, and the rules version that
/// granted it: [CallGoesAsStartingModel] when no one has chosen,
/// [CallGoesAsChoice] when the newest choice still stands, or
/// [CallGoesAsStartingModelAfterWithdrawal] when the rules no longer cover
/// it.
sealed class CallSettingsGranted {
  const CallSettingsGranted();

  /// The rules version that granted it.
  EntryId get rules;

  /// The account and model the call goes out as.
  ModelAndAccount get settings;

  /// The effort it is sent at; null sends none, so the model's own default
  /// applies.
  Effort? get effort;

  /// What let the call through, for its [Allow].
  AllowedBy get allowedBy;
}

/// No one has chosen, so the call goes as [settings], the starting model of
/// the rules version written as [rules], at the model's own default effort.
final class CallGoesAsStartingModel extends CallSettingsGranted {
  const CallGoesAsStartingModel(this.settings, {required this.rules});

  @override
  final ModelAndAccount settings;

  @override
  final EntryId rules;

  @override
  Effort? get effort => null;

  @override
  AllowedBy get allowedBy => AllowedByStartingModel(rules: rules);
}

/// The call goes as the person's newest allowed choice, the flight director's
/// decision on it written as [decision]: its [settings] at exactly the
/// [effort] the person chose, under [row] of the rules version written as
/// [rules], which still covers it.
final class CallGoesAsChoice extends CallSettingsGranted {
  const CallGoesAsChoice._(
    this.decision, {
    required this.settings,
    required this.effort,
    required this.row,
    required this.rules,
  });

  /// The call under [allowed], the flight director's decision written as
  /// [decision], whose row still covers it in the rules version written as
  /// [rules]. Every setting comes from [allowed], so none can disagree with
  /// the choice.
  CallGoesAsChoice.of(
    FlightDirectorAllowedCallSettingsChoice allowed, {
    required EntryId decision,
    required EntryId rules,
  }) : this._(
         decision,
         settings: allowed.settings,
         effort: allowed.effortChosen,
         row: allowed.row,
         rules: rules,
       );

  /// The [FlightDirectorAllowedCallSettingsChoice] entry.
  final EntryId decision;

  @override
  final ModelAndAccount settings;

  @override
  final Effort effort;

  /// The row that allowed the choice, looked up by name in [rules] rather
  /// than searched for again.
  final RuleName row;

  @override
  final EntryId rules;

  @override
  AllowedBy get allowedBy => AllowedByRow(row, rules: rules);
}

/// The row that allowed the choice the flight director's decision [withdrawn]
/// recorded no longer covers it in the rules version written as [rules],
/// so the call goes as that version's starting model, [settings], at the
/// model's own default effort, and the person can be told which choice was
/// withdrawn.
final class CallGoesAsStartingModelAfterWithdrawal extends CallSettingsGranted {
  const CallGoesAsStartingModelAfterWithdrawal(
    this.settings, {
    required this.withdrawn,
    required this.rules,
  });

  @override
  final ModelAndAccount settings;

  /// The [FlightDirectorAllowedCallSettingsChoice] entry no longer covered.
  final EntryId withdrawn;

  @override
  final EntryId rules;

  @override
  Effort? get effort => null;

  @override
  AllowedBy get allowedBy => AllowedByStartingModel(rules: rules);
}

/// The flight director's decision that the person [chooser] resolves to, [person],
/// may choose [settings] at [effortChosen] on the trajectory named
/// [trajectoryId], under the row [row] of the rules version written as
/// [rules]. It answers the docking station's settings choice written as
/// [choice]. A choice it refuses changes nothing and is written as an
/// [FlightDirectorRefusedCallSettingsChoice] instead.
///
/// Every later model call on the trajectory goes as the newest of these
/// whose row still covers it, checked again against the newest rules at
/// each call, so a row narrowed after the choice withdraws it.
final class FlightDirectorAllowedCallSettingsChoice {
  const FlightDirectorAllowedCallSettingsChoice({
    required this.trajectoryId,
    required this.choice,
    required this.chooser,
    required this.person,
    required this.row,
    required this.rules,
    required this.settings,
    required this.effortChosen,
  });

  /// The kind of the logbook entry the flight director keeps it as.
  static final SenderWritableKind kind = Kind.parse(
    'flight-director-allowed-call-settings-choice',
  )!; // a kind's letters

  /// [json] read back, strictly: a key it does not know, or a part that is
  /// not what it names, throws a [FormatException] naming the part.
  static FlightDirectorAllowedCallSettingsChoice fromJson(
    JsonObject json, [
    String field = 'allowedChoice',
  ]) => _at(field, () {
    _exactly(field, json, const {
      'trajectory',
      'choice',
      'chooser',
      'person',
      'row',
      'rules',
      'settings',
      'effortChosen',
    });
    return FlightDirectorAllowedCallSettingsChoice(
      trajectoryId:
          TrajectoryId.parse(json.string('trajectory')) ??
          (throw FormatException('$field.trajectory: not a trajectory')),
      choice: _entryId(json, 'choice', field),
      chooser:
          ActorId.parse(json.string('chooser')) ??
          (throw FormatException('$field.chooser: not an actor')),
      person:
          PersonName.parse(json.string('person')) ??
          (throw FormatException('$field.person: not a person')),
      row: _ruleName(json, 'row', field),
      rules: _entryId(json, 'rules', field),
      settings: _settings(json, field),
      effortChosen: _effort(json, 'effortChosen', field),
    );
  });

  final TrajectoryId trajectoryId;

  /// The docking station's settings choice entry this answers.
  final EntryId choice;

  /// The account the person chose from.
  final ActorId chooser;

  /// Whom [chooser] resolved to on the rules version's people list.
  final PersonName person;

  /// The row that lets [person] choose these settings.
  final RuleName row;

  /// The rules version [row] was found in.
  final EntryId rules;

  final ModelAndAccount settings;

  /// Always a level: the one the dialog showed when the person changed
  /// nothing. The flight director sends exactly this.
  final Effort effortChosen;

  JsonObject toJson() => JsonObject.of({
    'trajectory': trajectoryId.hex,
    'choice': choice.hex,
    'chooser': chooser.value,
    'person': person.value,
    'row': row.value,
    'rules': rules.hex,
    'settings': settings.toJson(),
    'effortChosen': effortChosen.wire,
  });
}

/// The flight director's decision that the docking station's settings choice
/// written as [choice], made by [chooser] on the trajectory named
/// [trajectoryId], is refused, because of [reason]. Later model calls go
/// as they would have without it; the entry is there so the person can be
/// told why.
///
/// A kind of its own, never a case of [FlightDirectorAllowedCallSettingsChoice],
/// so reading the newest allowed choice can never pick up a refusal.
final class FlightDirectorRefusedCallSettingsChoice {
  const FlightDirectorRefusedCallSettingsChoice({
    required this.trajectoryId,
    required this.choice,
    required this.chooser,
    required this.reason,
  });

  /// The kind of the logbook entry the flight director keeps it as.
  static final SenderWritableKind kind = Kind.parse(
    'flight-director-refused-call-settings-choice',
  )!; // a kind's letters

  /// [json] read back, strictly: a key it does not know, or a part that is
  /// not what it names, throws a [FormatException] naming the part.
  static FlightDirectorRefusedCallSettingsChoice fromJson(
    JsonObject json, [
    String field = 'refusedChoice',
  ]) => _at(field, () {
    _exactly(field, json, const {'trajectory', 'choice', 'chooser', 'reason'});
    return FlightDirectorRefusedCallSettingsChoice(
      trajectoryId:
          TrajectoryId.parse(json.string('trajectory')) ??
          (throw FormatException('$field.trajectory: not a trajectory')),
      choice: _entryId(json, 'choice', field),
      chooser:
          ActorId.parse(json.string('chooser')) ??
          (throw FormatException('$field.chooser: not an actor')),
      reason: ChoiceRefusal.fromJson(json.raw('reason'), '$field.reason'),
    );
  });

  final TrajectoryId trajectoryId;

  /// The docking station's settings choice entry this answers.
  final EntryId choice;

  /// The account the person chose from.
  final ActorId chooser;

  final ChoiceRefusal reason;

  JsonObject toJson() => JsonObject.of({
    'trajectory': trajectoryId.hex,
    'choice': choice.hex,
    'chooser': chooser.value,
    'reason': reason.toJson(),
  });
}

/// The flight director's record that the choice it allowed in the decision written
/// as [withdrawn] no longer covers the trajectory named [trajectoryId]: the
/// rules version written as [rules] has no row for it, so model calls go as
/// that version's starting model, [settings], until someone chooses again.
///
/// Written once, at the first model call that finds the choice withdrawn,
/// never at each call after it, so the person is told once. A choice
/// covered again and later withdrawn again is a new withdrawal and gets a
/// new entry.
final class FlightDirectorWithdrewCallSettingsChoice {
  const FlightDirectorWithdrewCallSettingsChoice({
    required this.trajectoryId,
    required this.withdrawn,
    required this.rules,
    required this.settings,
  });

  /// The kind of the logbook entry the flight director keeps it as.
  static final SenderWritableKind kind = Kind.parse(
    'flight-director-withdrew-call-settings-choice',
  )!; // a kind's letters

  /// [json] read back, strictly: a key it does not know, or a part that is
  /// not what it names, throws a [FormatException] naming the part.
  static FlightDirectorWithdrewCallSettingsChoice fromJson(
    JsonObject json, [
    String field = 'withdrewChoice',
  ]) => _at(field, () {
    _exactly(field, json, const {
      'trajectory',
      'withdrawn',
      'rules',
      'settings',
    });
    return FlightDirectorWithdrewCallSettingsChoice(
      trajectoryId:
          TrajectoryId.parse(json.string('trajectory')) ??
          (throw FormatException('$field.trajectory: not a trajectory')),
      withdrawn: _entryId(json, 'withdrawn', field),
      rules: _entryId(json, 'rules', field),
      settings: _settings(json, field),
    );
  });

  final TrajectoryId trajectoryId;

  /// The [FlightDirectorAllowedCallSettingsChoice] entry no longer covered.
  final EntryId withdrawn;

  /// The rules version that no longer covers it.
  final EntryId rules;

  /// The starting model calls fall back to.
  final ModelAndAccount settings;

  JsonObject toJson() => JsonObject.of({
    'trajectory': trajectoryId.hex,
    'withdrawn': withdrawn.hex,
    'rules': rules.hex,
    'settings': settings.toJson(),
  });
}

/// [call] as the logbook holds it: one key naming its case.
Object? _callSettingsToJson(CallSettingsGranted call) => switch (call) {
  CallGoesAsStartingModel(:final settings, :final rules) => {
    'startingModel': {'settings': settings.toJson(), 'rules': rules.hex},
  },
  CallGoesAsChoice(
    :final decision,
    :final settings,
    :final effort,
    :final row,
    :final rules,
  ) =>
    {
      'choice': {
        'decision': decision.hex,
        'settings': settings.toJson(),
        'effort': effort.wire,
        'row': row.value,
        'rules': rules.hex,
      },
    },
  CallGoesAsStartingModelAfterWithdrawal(
    :final settings,
    :final withdrawn,
    :final rules,
  ) =>
    {
      'startingModelAfterWithdrawal': {
        'settings': settings.toJson(),
        'withdrawn': withdrawn.hex,
        'rules': rules.hex,
      },
    },
};

/// [json] read back as [_callSettingsToJson] wrote it. Throws a
/// [FormatException] naming the part, from [field].
CallSettingsGranted _callSettingsFromJson(Object? raw, String field) {
  final (kind, value) = _soleCase(raw, field, _CallSettingsCase.values);
  final at = '$field.${kind.name}';
  return _at(at, () {
    final body = _object(at, value);
    return switch (kind) {
      _CallSettingsCase.startingModel => () {
        _exactly(at, body, const {'settings', 'rules'});
        return CallGoesAsStartingModel(
          _settings(body, at),
          rules: _entryId(body, 'rules', at),
        );
      }(),
      _CallSettingsCase.choice => () {
        _exactly(at, body, const {
          'decision',
          'settings',
          'effort',
          'row',
          'rules',
        });
        return CallGoesAsChoice._(
          _entryId(body, 'decision', at),
          settings: _settings(body, at),
          effort: _effort(body, 'effort', at),
          row: _ruleName(body, 'row', at),
          rules: _entryId(body, 'rules', at),
        );
      }(),
      _CallSettingsCase.startingModelAfterWithdrawal => () {
        _exactly(at, body, const {'settings', 'withdrawn', 'rules'});
        return CallGoesAsStartingModelAfterWithdrawal(
          _settings(body, at),
          withdrawn: _entryId(body, 'withdrawn', at),
          rules: _entryId(body, 'rules', at),
        );
      }(),
    };
  });
}

/// The cases [_callSettingsFromJson] reads, each an object.
enum _CallSettingsCase implements _WireCase {
  startingModel,
  choice,
  startingModelAfterWithdrawal;

  @override
  bool get bare => false;
}
