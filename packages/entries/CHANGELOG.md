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
