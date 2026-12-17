## 0.1.0

- The flight director's decision on a proposed action, its refusal of an
  entry it did not decide, and its rulings on a call settings choice, as
  entries of their own kinds, `flight-director-decision-on-action`,
  `flight-director-allowed-call-settings-choice`,
  `flight-director-refused-call-settings-choice` and
  `flight-director-withdrew-call-settings-choice`.
- `readForDriver` decides who a decision is for from its head before
  reading the rest, and takes the driver from `is_driver_unit_take_loop`.
- An allowed post holds a `GrantToPostAsWebRequests`, so it can't hold a
  post through a driver.
- An allowed run names the file it starts: `GrantRun` takes the
  `ProgramsFolder` the program is started from, and `AllowedRun.file` is
  that folder and the proposal's program name, an `AbsoluteProgramPath`
  recorded as the run's `file`. A recorded run whose file is not the one
  its program names is refused. The program driver runs that file as
  given, with no PATH search.
- `Suit` comes from `is_trajectory_os_user_vocabulary`, and `Args`,
  `ProgramsFolder` and `AbsoluteProgramPath` from
  `is_program_request_vocabulary` 0.7.1.
- `readForDriver` takes the trajectory now wearing the driver's suit,
  `wornBy`, and an allow to the driver decided on any other trajectory
  is `NotForThisWearing`: it was decided under that wearing's terms, such
  as its network, so it is never carried out in another.
