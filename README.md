# Zeus installer

This installer prepares a Mac for Zeus.
It installs the tools that Zeus needs and copies the private zeus repo to `~/Code/zeus`.

This repo contains only the installer and the code of the Zeus app.
It contains no Zeus content and no secrets.
You can get the zeus repo, the Zeus Editor plugin, and the Zeus app only with a GitHub account that has access.

## Before you start

1. Make a GitHub account at [github.com](https://github.com) and turn on 2FA.
2. Send your GitHub username to Theo for access to the private Zeus repos:
   `zeus`, `zeus-editor`, `YAML-builder`, `celonis-ocpm`, and `celonis-pql`.

## Install the Zeus app (recommended)

1. Press Cmd + Space, type "Terminal", and press Enter.
2. Copy this line, paste it into Terminal, and press Enter:

```bash
curl -fsSL https://raw.githubusercontent.com/theo-henry/zeus-install/main/install-app.sh | bash
```

3. Follow the instructions on the screen.
   The line runs steps 1 to 5 of the installer: Git, Python (Anaconda), the GitHub CLI, the GitHub login, and the check of your access to all the private Zeus repos.
   If your account has no access to one of the repos, the line stops there and downloads nothing.
4. Then the line downloads the newest Zeus app from a release of the private zeus repo, installs it, and opens it.
   Its setup window shows each tool that Zeus needs, with a tick for each tool that is already installed.
   Click **Install**. The window shows the installer output and the questions to answer.
5. When the setup is complete, click **Start Zeus**.

After that, click Zeus in the Dock. You do not need Terminal.
The Zeus app runs the `zeus` command in a hidden terminal and shows the Zeus chat and the Zeus Editor in its own window.
Each tab has its own Zeus session.
Closing a tab, or quitting the app, stops that Zeus session, so no Claude Code session stays open in the background.
The one exception is an automation that is turned on: it runs at its planned times also while the app is closed (see **Automations** in [app/README.md](app/README.md)).
When Zeus still runs a task in a tab (a Claude turn or a background terminal task), the app asks first; the chat stays in the history.
The red close button of the window quits the whole app, as Cmd+Q does; Cmd+W closes one tab.
Running `zeus` in Terminal still works next to the app.

The app is not on a public download page.
It is in a release of the private zeus repo, and the install line downloads it with your GitHub login.
The app has no Apple Developer ID signature.
A browser marks its downloads, and macOS then blocks such an app until you click
**System Settings > Privacy & Security > Open Anyway**.
A download with the GitHub CLI has no such mark, so the app opens without that step.

### Updates

The Zeus app updates itself each time it starts, before a Zeus session starts.
It asks the private zeus repo, with your GitHub login, for the newest app release.
While the app checks, it shows the Zeus globe with "Checking for updates…".
When a newer version is available, the app downloads it and starts again in the new version.
Your settings, your workspace, and your chats do not change.
If the new version does not start, the app puts the old version back and starts it.
When you are offline, or your account has no access, the app starts its current version.
While the app runs, it checks again every 4 hours and after your Mac wakes.
When a new version is available, the **Update** button shows in the title bar of the chat window.
Click it to see what is new, then click **Update and Restart**.
**Zeus > Check for Updates…** checks at once and tells you the result, also when GitHub did not answer.
**Check for updates** in the settings of the chat also shows what is new, and **Update now** installs it.
The app waits until Zeus has finished its work in every tab, starts again in the new version, and opens the same tabs with their chats, projects, and unsent text.
The app writes each update step to `~/Library/Logs/zeus-install/zeus-app.log` (**Help > Open Install Logs**).
The Zeus content (`~/Code/zeus` and the plugins) updates itself each time Zeus starts, as before.

### You already have the Zeus app

Versions 0.1.0, 0.1.1, and 0.1.2 of the app cannot update themselves: their update always goes back to the old version.
**Zeus > About Zeus** shows your version.
To get the newest version, run the same install line one time in Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/theo-henry/zeus-install/main/install-app.sh | bash
```

Your projects and your history stay.
The line replaces only the app.
It does not change `~/Code/zeus` and its client folders, the Zeus settings in `~/Library/Application Support/Zeus`, your Claude chats in `~/.claude`, or your plugins.

- The line shows your version and the newest version, replaces the app, and opens the new app.
  From the new version on, the app updates itself again.
- When your app is already the newest version, the line tells you and opens it.
- When the Zeus app is open, the line closes it as when you quit it.
  When Zeus still runs a task in a tab, the app asks you first.
  If you click **Cancel**, the app stays open, and after 2 minutes the line stops without a change.
- The line keeps the old app until the new app has started.
  If the new app does not start, the line puts the old app back and opens it.

### The Zeus app

| Feature | Where |
| --- | --- |
| New tab with a new Zeus session | File > New Tab (Cmd + T) or File > New Chat (Cmd + N) |
| Show or hide the live terminal of the tab | View > Show or Hide Terminal (Cmd + J) |
| Setup window again, for example after a failed step | Zeus > Zeus Setup… |
| Menu bar icon with the running sessions, and Open and Stop for each | Zeus > Show in Menu Bar |
| Keep Zeus in the Dock | Zeus > Keep in Dock, or the option in the setup window |

Links to other websites open in your default browser. Zeus Editor pages stay in the app.

The app runs its own copy of `install.sh` in app mode (`ZEUS_INSTALL_APP=1`).
In app mode, the installer prints `@@zeus` status lines for the checklist, `--check` only reports which steps are done,
and two more steps run: the Zeus skill plugins (step 12) and the Claude login (step 13).
Steps 14 to 16 set up EU mode (see [EU mode](#eu-mode)).
The steps, their order, and their numbers come from one step table in `install.sh` (`STEP_TABLE`).
Each status line names its step by a key, such as `claude-login`, not by a number.
The first line of a run gives the keys in order, and the last line gives the run result (`end ok` or `end failed`).
The app shows a setup as finished only after `end ok` and a result for each step.
To build the app, see [app/README.md](app/README.md).

## Install in Terminal only

1. Press Cmd + Space, type "Terminal", and press Enter.
2. Copy this line, paste it into Terminal, and press Enter:

```bash
curl -fsSL https://raw.githubusercontent.com/theo-henry/zeus-install/main/install.sh | bash
```

3. Follow the instructions on the screen.

If the installer stops, it tells you why.
Fix the problem, then run the same line again.
The installer skips each step that is already done.

## What the installer does

| Step | Tool | Skipped when |
| --- | --- | --- |
| 1 | Git (Xcode Command Line Tools) | They are already installed. |
| 2 | Python (Anaconda) | conda is already installed, or Python 3.10 or later and the GitHub CLI are already installed. |
| 3 | GitHub CLI (from conda-forge) | `gh` is already installed. |
| 4 | GitHub login in the browser | You are already logged in. |
| 5 | Check of your access to all the private Zeus repos (`zeus`, `zeus-editor`, `YAML-builder`, `celonis-ocpm`, `celonis-pql`) | Never skipped. It only reads. The installer lists all the repos you cannot reach and stops here, before it installs more. |
| 6 | Node.js 24 in `~/.local/node` | Node.js 18.20.5 or later is already installed. |
| 7 | Claude Code, or an update of an installed Claude Code to the newest version, with the method that installed it: `claude update` (the native install), npm (an npm install, in its own folder), or Homebrew (`brew upgrade --cask`). The summary shows the version. | Never skipped. When Claude Code is already the newest version, the summary shows "up to date". A failed update, or an update that does not finish in 5 minutes, is a warning: the installer continues with the installed version and tells you how to update it later. |
| 8 | Celonis content-cli | `content-cli` is already installed. |
| 9 | Copy of the zeus repo to `~/Code/zeus`, or an update of an existing copy (fast-forward only, local work is never discarded) | The copy is already up to date or already has the Zeus version that Zeus Editor needs, or it cannot update safely. Then the installer tells you how Zeus gets the update. |
| 10 | Zeus Editor plugin (`zeus-editor@zeus-editor`, for your user) | Never skipped. An existing install is updated. |
| 11 | The `zeus` command in `~/.local/bin` | The command is already installed and up to date. |
| 12 | Google Cloud CLI 593.0.0 in `~/google-cloud-sdk`, for the Google sign-in of EU mode. The installer checks the SHA-256 of the official macOS archive and does not change your shell profile. gcloud needs Python 3.10 or later: when the first Python on your `PATH` is older (the Python of macOS is 3.9), Zeus runs gcloud with a Python 3.10 or later of this Mac, such as Anaconda's (`CLOUDSDK_PYTHON`), and says so; the Zeus app does the same. When gcloud does not run, the step shows its error and the fix. | `gcloud` is already installed and runs (on your `PATH`, in `~/google-cloud-sdk`, or from Homebrew). |
| 13 | The Zeus plugins of EU mode (Zeus Editor and the skill plugins) in the EU Claude folder `~/.zeus/eu/claude`, the first-start settings of that folder, and the status line of Standard Claude Code (see [EU mode](#eu-mode)). That folder is in the EU vault, so the step runs only while the vault is open. | Simple EU (the default): EU uses the plugins of Standard, so the step has nothing to do. With isolation: the EU vault is not open (or not made yet). The Zeus app asks you to run the setup again after it opened the vault. Installed plugins are updated. |
| 14 | Google sign-in of EU mode: `gcloud auth application-default login` in the browser, a check of the access of your Google account to the EU project, and the EU project as the quota project of the sign-in. The installer asks first; answer `n` if you do not use EU mode. It then asks whether you already set up Google Cloud with your Apolix email: if not, it opens https://console.cloud.google.com/ so that you sign in there and accept the terms, and then it starts the sign-in. A sign-in that did not complete (the Cloud access box was not ticked, Google's page was closed, or the account never accepted the terms) says why and offers a new try, up to 3 times. The access check costs nothing: it calls no model. Without access, the step shows the message for the two roles with your Google account (see [Set up EU mode](#set-up-eu-mode)). When gcloud does not run, the step says so and asks nothing. | You are already signed in with access to the EU project. While you are signed out, the installer asks on each run. |
| 15 | The Zeus app in `/Applications` (`~/Applications` without administrator rights), from the newest app release of the private zeus repo. An installed older app is updated in its folder, as with the install line (see [You already have the Zeus app](#you-already-have-the-zeus-app)). | The app is already the newest version, or an older app is open (quit it, then run the line again). A failed download does not stop the installer. |

The installer does not use `sudo`.
Your Mac password can be necessary only for the Apple pop-up in step 1.
The installer asks you to accept the Anaconda license before it installs Anaconda.
Logs for Anaconda, the GitHub CLI, and the Claude Code update are in `~/Library/Logs/zeus-install`.
A failed EU step (12 to 14, or 14 to 16 in the app) does not stop the installer.
This includes a Google account without access to the EU project.
It is a warning, the other steps continue, and the Zeus app is installed.
The app shows what EU mode is missing when you start an EU chat; run the setup again to finish it.

## After the install

When step 15 installed the Zeus app, it opens. Follow its setup window; it does the steps below for you.
Without the app:

1. Close Terminal and open a new Terminal window.
2. Type `cd ~/Code/zeus` and press Enter.
3. Type `claude` and press Enter.
   Log in to Claude in the browser the first time.
4. The Zeus Editor needs Node.js 22 or later.
5. Close Claude (Ctrl + C two times) and type these commands.
   `--scope user` installs the plugins for you, not in the Zeus folder.
   A plugin installed in the Zeus folder changes its `.claude/settings.json`, and then Zeus cannot update itself.

```text
claude plugin marketplace add theo-henry/YAML-builder --scope user
claude plugin install celonis-yaml-builder@yaml-builder --scope user
claude plugin marketplace add theo-henry/celonis-ocpm --scope user
claude plugin install celonis-ocpm@celonis-ocpm --scope user
claude plugin marketplace add theo-henry/celonis-pql --scope user
claude plugin install celonis-pql@celonis-pql --scope user
```

6. Open a new Terminal window.
7. Type `zeus` and press Enter.
   The `zeus` command starts Claude Code with the Zeus Editor and opens the chat page.
   When the Zeus Editor plugin is not installed, the command tells you to run the install line again.

## EU mode

EU mode runs Zeus with Claude on Google Vertex AI in the EU (location `eu`), for clients whose data must stay in the EU.
The default model is Claude Sonnet 5.5; Opus 5.5 and Haiku 5.5 are also available, and small background calls use Haiku 5.5.
Fable is not available in EU mode.
EU mode and Standard mode work in the same workspace, `~/Code/zeus`.
A project that you make in one mode is in the other mode at once.

EU mode has two forms. The EU launch profile of Zeus Editor (`eu-profile.json`) selects one with `isolation`:

- **Simple EU** (`isolation` is false, the default): an EU tab is a Standard tab in every way, with the same Claude Code folder (`~/.claude`), plugins, skills, settings, status line, and tools.
  Only the model account is different: Claude on Google Vertex AI in the EU with your Google account, in place of your Claude account.
  The app makes and opens no EU vault, asks for no Touch ID, and runs Standard without the read block.
  EU data access and the handover are not used.
- **EU with isolation** (`isolation` is true): EU runs apart from Standard, as described in the rest of this section.

With isolation, web search is available; web fetch and MCP servers are off.
EU mode keeps its Claude Code folder (`~/.zeus/eu/claude`), its Zeus Editor state (`~/.zeus/eu/editor`), and its client data in the EU vault.
The EU vault is an encrypted disk image (`~/Library/Application Support/Zeus/eu-vault.sparsebundle`) that the app opens at `~/.zeus/eu` with Touch ID.
Standard sessions can not read the vault.
Nothing of EU mode goes into `~/.claude`.
EU Claude Code shows the same status line as Standard Claude Code.
Each install and each EU session start in the app copy it again from `~/.claude/settings.json`, or remove it when Standard has none.
A status line that you set yourself in `~/.zeus/eu/claude/settings.json` stays as it is.

### Set up EU mode

1. Ask the Zeus maintainer to give your Google account access to the EU project.
   The maintainer gives the account two roles on the project `project-4bf0bacd-fec4-406b-a99`:
   Vertex AI User (`roles/aiplatform.user`) and Service Usage Consumer (`roles/serviceusage.serviceUsageConsumer`).
   The second role is necessary for the quota project of the sign-in and for the EU start check.
   Without it, the sign-in step or the EU start check fails with "no access".
2. Run the install line or Zeus > Zeus Setup… in the app.
   The EU steps are the same on every Mac (steps 12 to 14, or 14 to 16 in the app).
   The last EU step signs you in to Google: answer `y` (in the app: **Sign in to Google**).
   Then it asks whether you already set up Google Cloud with your Apolix email.
   If you did not, it opens https://console.cloud.google.com/: sign in there with your Apolix email and accept the terms.
   On Google's sign-in page, sign in with your Apolix email and tick every access box.
   If the sign-in does not complete, the setup says why and offers a new try.
   While you are signed out, each setup run asks again.
   When your account has no access yet, the step shows the message, and the rest of the setup completes.
   After you get the roles, run the setup again; you do not sign in again.
3. When you skipped the sign-in, or it expired, sign in later.
   In the app, the EU start page shows **Sign in to Google Cloud** when it is necessary.
   In Terminal, you can also use these two commands:

```text
gcloud auth application-default login
gcloud auth application-default set-quota-project project-4bf0bacd-fec4-406b-a99
```

4. With isolation, the first EU start in the app makes the EU vault (simple EU has no vault: the EU chat starts at once):
   - Choose **File > New EU Chat** (Shift+Cmd+T), or click **EU** in the mode switch of a tab and then **Start EU Chat**.
   - Confirm with Touch ID (or your login password). The app makes the vault and opens it.
   - The app says that the Zeus plugins of EU mode are missing. Click **Run the Zeus Setup**. The setup installs them in the open vault.
   - Start the EU chat again. The EU chat starts.

   Later EU starts ask for Touch ID once per app run, to open the vault.
   After an app update, macOS asks once for your login password so that the new app can read the key of the vault: click **Always Allow**.
   The vault locks when you quit the app.

The app does not use or remove the folders of EU mode from before the shared workspace: the old EU workspace `~/Code/zeus-eu` and the old files in `~/.zeus/eu`.

### Use EU mode in the app

- Each tab has its own mode, Standard or EU.
  Standard tabs and EU tabs run at the same time, also on the same project.
  An EU tab works like a Standard tab: the same chat, tab actions, Celonis steps, and dashboard steps.
  An EU tab shows a green **EU** badge in its label.
- To start an EU chat, choose **File > New EU Chat** (Shift+Cmd+T).
  **New Tab** (Cmd+T) and **New Chat** (Cmd+N) open a tab in the mode of the tab in front.
  The first tab after an app start has the mode of the tab that you used last.
- The mode switch at the right of the tab bar (`Standard | EU`) shows the mode of the selected tab.
  A click on the other mode asks first, then starts a new chat of that mode in the same tab.
  The old chat ends and stays in the history of its mode; your other tabs keep running.
  The app asks once more when the tab has unsent text or Zeus is working in it.
  You can also right-click a tab and choose **Switch Tab to EU…** or **Switch Tab to Standard…**.
- In simple EU, an EU chat starts at once, as a Standard chat does.
- With isolation, an EU chat starts only when the EU vault is open.
  When Touch ID is cancelled, the tab stays Standard.
  When the app starts with an EU tab and Touch ID is cancelled, it opens a Standard tab and says why.
- While the vault is open, a green lock shows at the right of the tab bar.
- After an app update, each tab opens again in its own mode.
  With isolation, the EU tabs wait for Touch ID to open the vault; an EU chat never opens in a Standard tab.
- Each mode has its own web data (cookies and storage) and its own terminal environment.
- With isolation, an EU tab shows **EU data access** in the tab bar for the project of the tab.
  It is off for each project until you turn it on.
  When it is on, Zeus can read client data rows of that project in EU mode (SQL results, data profiles, research results) and write row files into the project's folder in the EU vault.
  Only you can turn it on or off, with this switch; Zeus can not.
  Tell Zeus in the chat when you turned it on.
- In an EU tab, the tab bar shows an estimate of the EU cost in euros, at the daily reference rate of the European Central Bank.
  The estimate itself is in USD, from the token counts of the chat and the Vertex AI EU prices of the model; the tooltip shows the USD value.
  The euro value is only a conversion of that USD estimate at the ECB daily reference rate.
  It is not the amount that Google bills.
  When the app can not load the euro rate of today, it uses the last rate that it loaded, with its date.
  Without any euro rate, the cost shows in USD with the note "no euro rate".
- With a Zeus Editor that keeps the EU usage of this week, the tab bar shows a bar of your EU cost this week on this Mac against the weekly limit (50 EUR), and next to it the cost of this session.
  The bar is green, amber from 80 % of the limit, and full and red with a warning sign at or over the limit.
  The limit is not enforced.
  The week starts on Monday 00:00 and resets on Sunday 24:00, in the local time of the Mac.
  Click the bar to see the cost of each day that you used EU this week, the chats and models that cost most, and when the week resets.
- When the EU start fails, the tab shows why and what to do: sign in to Google Cloud, run the Zeus setup, try again, or switch the tab to Standard.

### Hand over EU work to Standard

The handover is for EU with isolation; in simple EU, both modes share all files.
EU work never goes to Standard by itself.
A person releases it in the app:

1. In an EU tab, click **Standard** in the mode switch, then click **Hand Over First…**.
2. Click **Ask Zeus in this chat**.
   The EU chat writes the handover summary of its project.
   Then click **Review…** next to the project.
   When no project has work to hand over, the window says why.
3. Review the summary and the files.
   The app copies them into its own folder (`~/Library/Application Support/Zeus/handover`), which EU Claude can not write, and scans them for client data with the Zeus scripts of the workspace, whose `scripts` folder EU Claude can not write.
   Each finding group is one value (with its places in all files), and the window shows the value.
   For each group, choose **Keep** (it is not client data, and it crosses as it is) or **Mask** (Zeus replaces it with `masked-<kind>-<n>` in every file).
   **Mask All** masks every group that you did not decide yet.
   An e-mail address or an IBAN can only be masked.
   You can also edit the summary (Zeus scans it again) and remove files.
4. Click **Release to Standard** (**Mask and Release** when you chose Mask). It is available when every group has a choice.
   The app masks the values, scans again, and stops when a new finding shows.
   If a step fails, the masks that are made stay, and **Back to the Review** keeps your choices.
   Then the app copies the released files into `~/Code/zeus/clients/<project>/handoff/from-eu/<id>/` and writes `released.json` there, with the kinds and the number of kept and masked values and the number of removed files, never a value or the path of a removed file.
   The Standard project must already exist.

The "Zeus feedback" section of the handover summary goes to Standard with the release.
Standard Zeus sends it, not EU mode.

## Release the Zeus app (maintainer)

The app releases are in the private zeus repo, with tags `app-v<version>` and the assets `Zeus.zip` and `Zeus.zip.sha256`.
The install line, step 15, and the self-update of the app use the newest of these releases.
Drafts, pre-releases, and the other releases of the zeus repo are not used.

CI keeps a `green` branch: the newest commit of `main` whose full tests passed.
After the tests of a push to `main` pass, the `green` job fast-forwards `refs/heads/green` to the tested commit with a plain `git push` over SSH.
It uses a write deploy key kept as the Actions secret `GREEN_DEPLOY_KEY`; it never forces, and it does nothing when `green` is already at or past the commit.
When the tests of `main` fail, one issue with the label `main-red` opens (or gets a comment), and it closes when the tests pass at the tip of `main`. A failure is ignored when a later commit of `main` already has a passing `Tests` job.
Protect `green` with a ruleset that blocks deletion and force pushes; the job only fast-forwards, so it passes the rule.
Pull requests run the fast test tier; pushes to `main` run the full tier.

CI makes a release by itself.
Each push to `main` runs the tests, and then the `release` job of `.github/workflows/ci.yml` finds the commit of the newest app release (in its notes).
When `app/`, `install.sh`, or `install-app.sh` changed since that commit, the job runs `app/release.sh` on a GitHub-hosted macOS runner.
The release has the next version (the newest app release plus 1 in the last number), and its notes list the subjects of all commits that changed these files since that commit.
The runs of `main` run one at a time, and a run never stops a running run, so two merges cannot take the same version.
The job never runs on the self-hosted runner.
If a newer commit is already on `main`, the job of the older commit does not release and shows a notice: the run of the newer commit releases all app changes since the newest app release.
The release job is in `.github/workflows/release-app.yml`, and only one release job runs at a time.

A CI run of `main` often does not release: GitHub finds no hosted macOS runner and cancels the job, or a test fails.
So the workflow `.github/workflows/release-reconcile.yml` checks `main` each time a CI run on `main` ends.
It also has a schedule of every 30 minutes, but GitHub starts scheduled runs late or not at all: in its first 21 hours (2026-12-05 and 2026-12-06), the schedule started only 3 of 42 runs, up to 9 hours apart.
So the schedule is only a second path, for a merge whose CI run never ends or never starts.
You can also start the check by hand in Actions.
When `main` has app changes after the newest app release, it looks at the newest CI run of the `main` commit:

- The tests passed, but no release was made: it runs the release job.
- GitHub found no runner for the tests (the job is cancelled and has no runner): it starts the failed and cancelled jobs of the run again, until the run has 3 attempts.
  Only the schedule and a start by hand do this, so that the attempts stay about 30 minutes apart.
- GitHub lost the run: it starts CI on `main`.
- The run is not complete: it waits, and the release job of the run releases.
- A test failed: it never starts the tests again.

When `main` has had unreleased app changes for more than 2 hours, the check fails and opens the issue "The Zeus app release is behind main" in this repo, or updates it when it is open.
The issue shows the cause, and it closes by itself when the app is released.
To release after a failed test, fix the test, or start CI by hand: in Actions, open CI, choose Run workflow, and select `main`.

The job needs the Actions secret `ZEUS_RELEASE_TOKEN` in this repo: a fine-grained personal access token with access to only the repo `theo-henry/zeus` and the permission Contents: read and write.
The token cannot do anything else.
To make the token, open GitHub > Settings > Developer settings > Fine-grained tokens, and set a date for it to expire.
Make a new token before that date, and replace the secret.
Without the secret the job fails with an error that names `ZEUS_RELEASE_TOKEN`, so CI on `main` is red until you add it.

To make a release by hand (for a version that you choose, or when CI cannot), run this on a Mac with the Xcode Command Line Tools and with `gh` logged in with write access to the zeus repo:

```bash
git switch main && git pull --ff-only
app/release.sh            # the newest app release plus 1 in the last number, or 0.1.0 for the first release
app/release.sh 1.2.0      # or a version that you choose, higher than the newest app release
```

The script stops when the working tree has changes or when the checkout is not the newest commit of `origin/main`.
It also stops when `app/Resources/globe.js` or the loader colour differ from zeus-editor (`app/check-globe-sync.sh`, see `app/README.md`).
CI skips this check with `ZEUS_SKIP_GLOBE_CHECK=1`, because its token cannot read the private zeus-editor repo.
It builds the app with `app/build.sh`, checks the zip (bundle identifier, version, and signature), and makes the release with `gh`.
The release is not marked as the latest release of the zeus repo.
No GitHub token is stored in the app or in the files of this repo.
The only token is the secret `ZEUS_RELEASE_TOKEN` of the release job (the scheduled check also uses it, only to read the app releases).

## When the installer says "no access"

Step 5 lists each private repo that your GitHub account cannot reach.
1. Check for invitations at [github.com/notifications](https://github.com/notifications).
   The installer also prints a link to the invitations page of each missing repo.
2. Accept each invitation.
3. If there is no invitation, send your GitHub username to Theo and ask for access to the repos in the list.
4. Run the same install line again.
