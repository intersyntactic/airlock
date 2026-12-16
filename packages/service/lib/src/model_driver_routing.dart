import 'package:checked_json/checked_json.dart';
import 'package:is_airlock_api/is_airlock_api.dart' show ModelDriver;
import 'package:is_logbook_format/is_logbook_format.dart' show DriverName;
import 'package:is_model_vocabulary/is_model_vocabulary.dart'
    show ModelSignInName;

/// [sockets]'s content read as sign-in -> [ModelDriver], one per entry: a
/// model driver's name is the OS user its own unit runs as (`is_airlock_api`'s
/// own design), the same [user] field this JSON holds for every sign-in —
/// read here for identity (`GrantsReaches.modelDriverOf`), never to dial a
/// socket. Throws [FormatException] for a malformed entry or a user that
/// collides with a file, program or web driver's own name.
Map<ModelSignInName, ModelDriver> modelDriversNamedBySignIn(String sockets) => {
  for (final MapEntry(:key, :value) in modelDriversBySignIn(sockets).entries)
    key:
        ModelDriver.named(
          DriverName.parse(value.user) ??
              (throw FormatException(
                '$key: user "${value.user}" is not a driver name',
              )),
        ) ??
        (throw FormatException(
          '$key: user "${value.user}" names a file, program or web driver, '
          'not a model driver',
        )),
};

/// [sockets]'s content (a JSON object, sign-in name -> `{"socket":
/// ..., "user": ...}`) read back strictly: a key that is not a sign-in's
/// name, or an entry missing either field as a string, throws a
/// [FormatException]. A sign-in's user lives in the same entry as its
/// socket, not a second map alongside it, so one can never be configured
/// without the other. Split out from [modelDriversNamedBySignIn] so the
/// map's shape is checkable on its own.
Map<ModelSignInName, ({String socket, String user})> modelDriversBySignIn(
  String sockets,
) {
  final object = JsonObject.decode(sockets);
  return {
    for (final key in object.keys)
      _signInNamed(key): _driverEntry(object.object(key)),
  };
}

({String socket, String user}) _driverEntry(JsonObject entry) =>
    (socket: entry.string('socket'), user: entry.string('user'));

ModelSignInName _signInNamed(String raw) =>
    ModelSignInName.parse(raw) ??
    (throw FormatException('$raw: not a sign-in name'));
