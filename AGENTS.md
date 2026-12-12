# Zeus installer

The installer and the native macOS app of Zeus.
`install.sh` installs Zeus, `install-app.sh` installs the app, and `app/` holds the Swift app and its tests.
Read `CONTRIBUTING.md` for the workflow and `app/README.md` for the app.

## Gate commands

Run these from the repository root before you push:

- `.github/scripts/lint.sh`: shellcheck, swift-format (bug-finding, import order and modern syntax; no layout rules), and the file-length check. Needs `shellcheck` 0.10.0 on your path (the version CI uses).
- `app/test/run-all.sh fast`: the script-level tests, about 90 seconds; pull requests run the same tier. `app/test/run-all.sh` runs every test, which starts real test app copies and takes about 25-30 minutes: run it on demand, for a change to an app-launching suite. CI runs it on `main`.
- `app/dev-bundle.sh`: builds `app/build/Zeus-dev.app`.

Turn on the pre-commit hook once per clone: `git config core.hooksPath .githooks`.
It runs the fast lint checks on the staged files.

## Rules

- A new code file has at most 1,000 lines. `.github/file-length-ratchet.txt` lists the files that are longer now; their limits only go down. Split a file instead of raising a limit.
- Write a test only for a stated intent or a reproduced bug, end to end first. Do not pin wording of documents.
- Do not change the release flow (`.github/workflows/release-*.yml`) unless the task asks for it. It releases only after the tests pass on `main`.
- Fix lint errors and test failures that you find, also outside the current task.

## Maintaining this file

Keep only knowledge that almost every session needs.
Do not repeat what a project or tool already shows; point to it.
Prefer to rewrite or prune entries over adding new ones.
