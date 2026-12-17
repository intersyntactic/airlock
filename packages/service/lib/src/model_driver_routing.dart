import 'package:checked_json/checked_json.dart';
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show ModelDriver;
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show DriverName;
import 'package:is_model_vocabulary/is_model_vocabulary.dart'
    show ModelSignInName;

/// [users]'s content, a JSON object of sign-in name -> the OS user its model
/// driver's unit runs as, read as sign-in -> [ModelDriver]: a model driver
/// is named by that user. Read for identity (`GrantsReaches.modelDriverOf`);
/// the flight director dials no driver. Throws [FormatException] for a key
/// that is not a sign-in name, a value that is not a string, or a user that
/// is not a driver name or names a file, program or web driver.
Map<ModelSignInName, ModelDriver> modelDriversNamedBySignIn(String users) {
  return {
    for (final (:key, :value, where: _) in JsonObject.decode(
      users,
    ).decodedFields((v) => v.asString()))
      _signInNamed(key): _modelDriverNamed(key, value),
  };
}

ModelDriver _modelDriverNamed(String signIn, String user) =>
    ModelDriver.named(
      DriverName.parse(user) ??
          (throw FormatException('$signIn: user "$user" is not a driver name')),
    ) ??
    (throw FormatException(
      '$signIn: user "$user" names a file, program or web driver, '
      'not a model driver',
    ));

ModelSignInName _signInNamed(String raw) =>
    ModelSignInName.parse(raw) ??
    (throw FormatException('$raw: not a sign-in name'));
