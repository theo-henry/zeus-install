# Contributing to the Zeus installer

**Pull requests must go through [no-mistakes](https://github.com/kunchenguid/no-mistakes), pass all checks, and get a human review before merge.**

The contributor is responsible for the change and the evidence that it works.
Review must not be the first time someone tests it.

AI-assisted contributions are welcome.
You must understand what the change does, check the generated code, and test the result yourself.

## Report a problem or an idea

Open an issue in [theo-henry/zeus](https://github.com/theo-henry/zeus/issues), the intake repository for all Zeus repositories.
The maintainer triages each issue and moves it to the repository that owns it.
Do not open a pull request to report a problem.

Write what you did, what you expected, and what happened.
Do not put client data in an issue: no rows, values, screenshots, project names, URLs, emails, or keys.

## Workflow

1. Fork this repository and clone the parent repository, `https://github.com/theo-henry/zeus-install.git`.
   Keep `origin` pointed at the parent repository.
2. Create a feature branch.
   Keep each pull request small and focused on one problem.
   Put unrelated fixes and refactors in separate pull requests.
3. Install [no-mistakes](https://github.com/kunchenguid/no-mistakes) and set your fork as its push target:
   Replace `YOUR-USERNAME` with your GitHub username.

   ```sh
   no-mistakes init --fork-url https://github.com/YOUR-USERNAME/zeus-install.git
   ```

4. Make the change and run the checks below.
   For a bug fix, first reproduce the problem, then verify that the fix stops it.
   Add or update tests as the test rule below says, and update the related documentation.
5. Review your diff and commit the change.
6. Push through the gate, with your feature branch name in place of `<branch>`:

   ```sh
   git push no-mistakes <branch>
   ```

7. Run `no-mistakes` to follow the pipeline and respond to its findings.
   It reviews, tests, and documents the change, then pushes the branch to your fork and opens the pull request against this repository.
8. Check the pull request description against the requirements below.
   Respond to review comments and run the checks again after changes.

Local checks help you find problems before the pipeline runs.
They do not replace no-mistakes: this repository checks its attestation on each pull request.

## Development and tests

Use a Mac with macOS 13.3 or later and the Xcode Command Line Tools (Swift 5.9 or later).
The app tests also use Node.js and Python 3.
Run these commands from the repository root.

Build a development app:

```sh
app/dev-bundle.sh
```

The output is `app/build/Zeus-dev.app`.
The first build downloads the whisper.cpp framework with the checksum in `app/Package.swift`.

Run the test command used by both [no-mistakes](.no-mistakes.yaml) and the pull request check of [CI](.github/workflows/ci.yml):

```sh
app/test/run-all.sh fast
```

The fast tier runs the script-level suites (PTY, plugin scope, installer steps, update checks, sign-in flows and more) and takes about 90 seconds.
When you changed `app/`, also run `swift build` in `app/`, as the pull request check does.

Run every test before a risky change, and as CI does on `main`:

```sh
app/test/run-all.sh
```

The full tier adds the suites that start real test app copies behind your other windows: automations, release build, self-update, upgrades, the integrations app test, and the app on a simulated new Mac.
GitHub and installer downloads are simulated, and the tests use temporary home folders.
Allow about 25-30 minutes on a busy Mac.
A new test folder needs a row in `app/test/run-all.sh` with its tier: `fast` for a script-level suite, `full` for one that starts the app.

Lint the shell scripts and the Swift app, and check the file lengths:

```sh
.github/scripts/lint.sh
```

It needs `shellcheck` 0.10.0 (the version CI uses; a newer one adds checks that the code does not meet yet) and the `swift format` command, which only the Swift 6 toolchain (Xcode 16 or later) includes.
`.swift-format` holds the rules: it checks for bugs, import order, and modern syntax, not layout.
To run only the fast checks on the staged files before each commit, turn on the versioned hook once per clone:

```sh
git config core.hooksPath .githooks
```

A new code file has at most 1,000 lines.
Some files are longer now; `.github/file-length-ratchet.txt` lists them with limits that only go down.
Lower a limit with `.github/scripts/check-file-length.sh --update` after you shorten a file, and split a file instead of raising its limit.

### Test rule

Write a test only for a stated intent or a reproduced bug.
Name the intent, such as the issue or the behavior a person asked for, in the test.
Test it end to end first, as close to how a person uses Zeus as the layer allows; go to a cheaper layer only when that layer sees the intent.
Use realistic data, and make each test able to fail on a describable bug.
Do not write a test that only checks that a document contains some words.
Do not do test-driven development unless the maintainer asks.

For a UI change, also use the changed screen and check the result yourself.
See [app/README.md](app/README.md) for individual test commands, debug settings, and screenshot capture.

## Pull request requirements

Each pull request must include:

- A clear description of the problem and what the change does.
  Link the issue when there is one.
- The commands you ran and their results.
  Describe manual test steps, expected behavior, and what you observed.
  State any checks you could not run and why.
  A check you did not run is not a passing check.
- Screenshots for UI changes, with the old and new states when useful.
  Use test data and remove private information.
- A test when the test rule asks for one, and documentation that matches the result.

Do not submit a generated diff that you cannot explain or have not tested.
Fix failing tests and review findings before asking for merge.

## Review and merge

Each pull request runs three checks:

- `Lint`: `.github/scripts/lint.sh` on a macOS runner.
- `Tests`: `app/test/run-all.sh fast` and, when `app/` changed, a debug `swift build`, on a macOS runner.
- `No main-red issue is open`: fails while an open `main-red` issue says the tests of `main` fail, unless the pull request has the label `fix-forward`.
- `PR must be raised via no-mistakes`: the pull request body must have a completed no-mistakes attestation for the current head commit.
  Keep that attestation in the body when you edit the description.

Only the maintainer merges pull requests.
Before merge, a human reviewer must approve the change, review findings must be resolved, and all checks must pass for the latest commit.
Passing automated checks does not replace human review.
`.github/CODEOWNERS` makes the maintainer the owner of all files.
