import 'package:checked_json/checked_json.dart';
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show ModelDriver;
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show DriverName;
import 'package:is_account_vocabulary/is_account_vocabulary.dart' show Account;

/// [users]'s content, a JSON object of account name -> the OS user its model
/// driver's unit runs as, read as account -> [ModelDriver]: a model driver
/// is named by that user. Read for identity (`GrantsReaches.modelDriverOf`);
/// the flight director dials no driver. Throws [FormatException] for a key
/// that is not an account name, a value that is not a string, or a user that
/// is not a driver name or names a file, program or web driver.
Map<Account, ModelDriver> modelDriversNamedByAccount(String users) {
  return {
    for (final (:key, :value, where: _) in JsonObject.decode(
      users,
    ).decodedFields((v) => v.asString()))
      _accountNamed(key): _modelDriverNamed(key, value),
  };
}

ModelDriver _modelDriverNamed(String account, String user) =>
    ModelDriver.named(
      DriverName.parse(user) ??
          (throw FormatException(
            '$account: user "$user" is not a driver name',
          )),
    ) ??
    (throw FormatException(
      '$account: user "$user" names a file, program or web driver, '
      'not a model driver',
    ));

Account _accountNamed(String raw) =>
    Account.parse(raw) ?? (throw FormatException('$raw: not an account name'));
