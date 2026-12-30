# Contributing to Kite

Bug reports and pull requests are welcome.

- **Bugs:** open an issue with the Kite version (Settings, About), your macOS version, the engine the tab was
  using (WebKit or Chromium) and the steps to repeat it.
- **Security problems:** write to legal@trykite.dev instead of opening an issue.
- **Changes:** open an issue first for anything bigger than a fix, so nobody works in vain.

## Building

You need a Mac with Xcode 26 or later.

```sh
scripts/build-app.sh debug      # build/Kite.app, with the self-tests
```

`README.md` lists the tests. Always run them with their own data folder, as shown there, so they don't touch
your browser profile. `scripts/regression-test.sh` repeats the bugs that were fixed before.

## How changes get in

This repository gets one commit per release or larger update, made from the repository Kite is developed in. An
accepted pull request is applied there with your name on it, arrives here with the next update, and is then
closed.

By sending a change you agree to publish it under the GNU General Public License, version 3 (`LICENSE`), and
confirm that you may.
