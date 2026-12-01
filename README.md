# Gemini 5-hour window keep-alive

A GitHub Actions workflow that sends Gemini one tiny message right after your 5-hour
usage window resets, so the next window starts immediately. It runs on GitHub's
servers, so your PC can be off.

It uses the official `@google/gemini-cli` authenticated with your Google account OAuth
credentials (`~/.gemini/oauth_creds.json`), targeting `gemini-2.5-pro` by default
(configurable via `GEMINI_MODEL` in `.github/workflows/gemini-5h-ping.yml`).

> This does not give you more usage, and weekly limits still apply. It only controls
> when your 5-hour windows start and reset.

## Modes

Switch modes on GitHub: **Actions → Gemini 5h ping → Run workflow**, pick a mode,
then click **Run workflow**. This works from your phone's browser too.

| Mode | What it does |
|---|---|
| `auto` | Pings right after every reset, so a window is always running. This is the normal behavior. Choosing it clears any plan. |
| `plan` | Enter when you'll start. It times one ping so your window resets `reset_after` minutes (default 60) after you start. Auto pings that would still be running at that moment are skipped. After that ping it goes back to `auto` on its own. |
| `ping-now` | Sends one ping right away. A plan stays in place. |
| `check` | What the outside timer runs every 5 minutes. It pings only if one is due and never changes a plan. You don't need to pick it. |

**Plan example:** start `tomorrow 9am`, reset_after `60`. It pings at about 5:00 AM,
so the window resets at about 10:00 AM. You use the rest of that window from 9 to 10,
then get a fresh 5 hours.

- `start` is Moscow (`Europe/Moscow`) time. Examples: `9am`, `18:30`, `tomorrow 9am`, `sat 10am`, `2026-09-20 14:00`.
- A time without a date that has already passed today means tomorrow.
- After midnight, `tomorrow` means the day after. Use a day name like `mon 10am` to avoid mix-ups.
- If you start in less than about 4 hours, that exact reset is no longer possible.
  A new window starts as early as possible instead.
- Only one plan at a time. A new plan replaces the old one.

Each run's summary shows the current mode and when the next ping goes out.

From a terminal with GitHub CLI:

```bash
gh workflow run gemini-5h-ping.yml -R mstepantsev/claude-5h-reset -f mode=plan -f start="mon 10am" -f reset_after=60
```

## How it works

1. Every 5 minutes, [cron-job.org](https://cron-job.org) asks GitHub to run a quick
   `check`. It sends **no message** unless a ping is less than 15 minutes away.
   GitHub's own schedule is only an hourly backup, because GitHub skips many
   scheduled runs when it's busy.
2. When a ping is close, the job waits until the ping time (1 minute after the reset,
   or the plan's ping time) and sends one short `gemini-2.5-pro` message via `@google/gemini-cli`.
3. Because Gemini CLI does not return a server reset timestamp on normal replies, the
   workflow saves `now + 5 hours` (in the Actions cache) for the next check. If a ping
   hits a `429` / quota-exhausted error, it tries to parse the reset delay from the
   error message (or retries in 30 minutes) instead of failing the run.

The scripts in `scripts/` hold the logic: `plan.sh` saves a plan, `decide.sh` picks
the next ping time, and `ping.sh` sends the ping.

A weekly `keepalive` job stops GitHub from disabling the schedule after 60 days of
repo inactivity (a public-repo rule).

## Setup

### 1. Gemini OAuth credentials

1. On any computer with Node.js, run:

   ```bash
   npx @google/gemini-cli
   ```

   Choose **Login with Google** and sign in in the browser. Once signed in, exit the CLI.
   It saves your OAuth credentials to `~/.gemini/oauth_creds.json`.
2. Copy the full contents of `~/.gemini/oauth_creds.json`:

   ```bash
   cat ~/.gemini/oauth_creds.json
   ```

3. Repo → Settings → Secrets and variables → Actions → New repository secret.
   Name it `GEMINI_OAUTH_CREDS` and paste the JSON as the value.
4. *(Optional, for Google Workspace / Code Assist accounts only)* Add a
   `GOOGLE_CLOUD_PROJECT` repository secret with your GCP project ID.

### 2. GitHub token for the outside timer

1. Open <https://github.com/settings/personal-access-tokens/new> (fine-grained token).
2. **Token name:** `cron-job.org gemini ping`. **Expiration:** 1 year, or whatever you prefer.
3. **Repository access:** *Only select repositories* → `mstepantsev/claude-5h-reset`.
4. **Permissions → Repository permissions → Actions:** *Read and write*. Leave
   everything else as it is.
5. Click **Generate token** and copy it. You won't be able to see it again.

### 3. cron-job.org

1. Create a free account at <https://cron-job.org> (or edit your existing cronjob).
2. **Title:** `Gemini 5h check`
3. **URL:** `https://api.github.com/repos/mstepantsev/claude-5h-reset/actions/workflows/gemini-5h-ping.yml/dispatches`
4. **Execution schedule:** every 5 minutes.
5. In the **Advanced** section:
   - **Request method:** `POST`
   - **Headers:**
     - `Accept` = `application/vnd.github+json`
     - `Authorization` = `Bearer ` followed by the GitHub token from step 2
     - `X-GitHub-Api-Version` = `2022-11-28`
     - `Content-Type` = `application/json`
   - **Request body:** `{"ref":"main","inputs":{"mode":"check"}}`
6. Save. Each call should get a **200** (or **204**) response, and new `check` runs
   appear in the Actions tab.

### 4. Test

Run workflow **Gemini 5h ping** with mode `ping-now`. The run summary should show
`Gemini (gemini-2.5-pro) replied: ok` and **Next reset: …** (5 hours from now).

## Are my tokens safe?

- **Gemini OAuth creds:** stored as an encrypted GitHub Actions secret. Nobody can view
  it, not even you, after saving. You can only replace or delete it. Forks and pull
  requests from other people don't get access to secrets.
- **GitHub token in cron-job.org:** it can only start and manage workflow runs in this
  one repo. It can't read your secrets, change code, or touch your other repos. If it
  ever leaks, delete it at <https://github.com/settings/personal-access-tokens>.
- Only people with write access to this repo could change the workflow, and that's
  just you. Don't add collaborators, and keep 2FA on your GitHub account.
- This is a public repo, so anyone can read the run logs. They only show Gemini's
  `ok` reply, your reset times and your planned start times.

## Maintenance

- **Token renewal:** if the Google OAuth refresh token is revoked or expires, re-run
  `npx @google/gemini-cli` locally and update the `GEMINI_OAUTH_CREDS` secret.
- **Pause:** disable the cron job on cron-job.org, and in GitHub go to Actions tab →
  *Gemini 5h ping* → `...` → Disable workflow.

## Cost

- **Gemini usage:** about 5 very short `gemini-2.5-pro` messages a day.
- **GitHub minutes:** ~290 short checks a day, free on public repos.
