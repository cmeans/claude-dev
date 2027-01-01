# GitHub App: claude-dev Bot Identity

## Goal

Give Claude Code a distinct commit identity (`claude-dev[bot]`) with GitHub-verified signatures on all awareness repos. Commits from Claude Code should be visually distinguishable from Chris's commits in git log and on GitHub.

## Scope

Configuration and scripting only. No changes to any application code.

## GitHub App Configuration

### Create the App

- **Location:** github.com/settings/apps/new (personal account)
- **Name:** `claude-dev`
- **Homepage URL:** `https://github.com/cmeans/claude-dev`
- **Webhook:** Disabled (no server-side events needed)
- **Permissions:**
  - Contents: Read & write (push commits)
  - Pull requests: Read & write (create/update PRs)
  - Issues: Read & write (add/remove labels)
  - Metadata: Read (required baseline)
- **Where can this be installed:** Only on this account

### Generate Private Key

- After creation, generate a private key from the app settings page
- Download to `~/.claude/github-app/claude-dev.pem`
- `chmod 600 ~/.claude/github-app/claude-dev.pem`

### Install on Repos

Install the app on these 5 repositories:

1. `cmeans/mcp-awareness`
2. `cmeans/awareness-edge`
3. `cmeans/awareness-canvas`
4. `cmeans/mcpawareness.com`
5. `cmeans/mcp-awareness-infra` (private)

More repos can be added later from Settings > Applications > Configure without reinstalling.

### Record IDs

After creation and installation, note:
- **App ID** — visible on the app's settings page (General tab, "About" section)
- **Installation ID** — visible in the URL when configuring the installation (`/installations/NNNNN`)

Store them in the claude-dev repo (`github-app/config`), with each installation the bot may use in `INSTALLATIONS` (claude-dev#35):

```
APP_ID=XXXXXX
INSTALLATION_ID=YYYYYY
INSTALLATIONS="owner:YYYYYY other-org:ZZZZZZ"
PRIVATE_KEY=~/.claude/github-app/claude-dev.pem
```

This file is safe to commit — it contains only IDs and a path, not secrets. The `.pem` file stays outside the repo at the referenced path.

## Token Generation Script

`github-app/get-token.sh` — generates a short-lived installation token from the app's private key.

### How it works

1. Build a JWT (RS256-signed) with the App ID as `iss` claim, 10-minute expiry
2. Choose the installation by the owner of the repo being worked on (claude-dev#35): an installation's token reaches only its own account's repos, and the app is installed on more than one account (cmeans, the credential-lockbox org). The owner is the script's argument (`OWNER` or `OWNER/REPO`), else `$GH_APP_OWNER`, else `origin`'s owner in the current directory; with none, the configured `INSTALLATION_ID`. The owner must be listed in `github-app/config`'s `INSTALLATIONS` (owner:id pairs): the app is public, so any account can install it, and an unlisted owner gets no token. Asked for by argument or `$GH_APP_OWNER`, an unlisted owner is an error; when it only came from `origin` (an upstream clone), the configured installation is used, with a warning. A new account, or a reinstall (a new id), is a one-line change to `INSTALLATIONS` (a reinstall on cmeans changes `INSTALLATION_ID` too).
3. POST to `https://api.github.com/app/installations/{id}/access_tokens` with the JWT as Bearer auth. Given `OWNER/REPO`, the request names that repo (`{"repositories":["REPO"]}`), so the token reaches only it (claude-dev#38). Given `OWNER`, or nothing, it names none, and the token reaches every repo of that installation
4. Extract the `token` field from the JSON response
5. Print the token to stdout (callers capture it)

`activate.sh` calls it with no argument, so `GH_TOKEN` is for `$GH_APP_OWNER` if set, else for the owner of `origin` in the directory where `activate.sh` was last sourced (the configured cmeans installation when that directory has no github.com `origin`). Since Dev re-sources it in push calls and after a 401, that's not always the repo the session started in. The git credential helper mints per push, for the pushed repo only (the rendered config sets `credential.useHttpPath`, so git passes the repo path), falling back to `GH_TOKEN`; one session can push under two owners. This covers https and `git@github.com:` origins (the rendered config's `pushInsteadOf` sends the latter over https); an `ssh://git@github.com/…` origin isn't rewritten, so its push goes over SSH and never reaches the helper (`bot-git-push.sh` normalizes it). `gh` calls use `GH_TOKEN`, so a `gh` call to another owner's repo needs `t=$(get-token.sh OWNER/REPO) && GH_TOKEN=$t gh …` (never `GH_TOKEN=$(…) gh …`, which runs `gh` as the keyring account when the mint fails).

What each call gets:

| Call | The token reaches |
|---|---|
| `get-token.sh OWNER/REPO` | that repo |
| `get-token.sh OWNER` | every repo of that owner's installation: the deliberate way to ask for a wide token |
| `get-token.sh` with no argument, and so `activate.sh` | every repo of the installation chosen as in step 2 (one repo if `$GH_APP_OWNER` is set to `OWNER/REPO`) |
| a push through the credential helper | the pushed repo; if that mint fails, or git sends no `OWNER/REPO` path, whatever `GH_TOKEN` reaches |

So a session's own `GH_TOKEN` is still wide: with it, `gh` can write to every repo of that installation. Narrowing it is a separate step, and wouldn't confine the session: `get-token.sh` and the helper mint for any repo of a listed owner. A one-repo token limits what that token can do if it's leaked or used on the wrong repo.

A renamed repo needs its current name. GitHub refuses to mint for the old one (HTTP 422), so a push to an old URL uses `GH_TOKEN`, with a warning.

### Dependencies

- `openssl` (for RS256 signing — available on all systems)
- `curl` 7.55 or later (for GitHub API call; `get-token.sh` uses `-H @-`)
- `jq` (for JSON parsing — already installed on Fedora workstation)

No Python, no npm, no external packages. Pure shell.

### Token lifetime

Installation tokens are valid for 1 hour. The script generates a fresh one on each invocation; nothing is cached.

## Claude Code Integration

### Git committer identity

When Claude Code uses the app token, git needs to know the bot identity:

```
GIT_COMMITTER_NAME="claude-dev[bot]"
GIT_COMMITTER_EMAIL="APP_ID+claude-dev[bot]@users.noreply.github.com"
GIT_AUTHOR_NAME="claude-dev[bot]"
GIT_AUTHOR_EMAIL="APP_ID+claude-dev[bot]@users.noreply.github.com"
```

The `APP_ID` in the email is replaced with the actual numeric app ID. This is GitHub's convention for bot commit attribution — commits will show the bot avatar and "Verified" badge.

### Activation

A wrapper script or shell hook sources `get-token.sh` and sets the environment. (This sketch is the original design: today's `github-app/activate.sh` runs `get-token.sh` from this repo and uses the rendered git config instead of the `GIT_*` variables, which it unsets.)

```sh
# Mint first, then export: `export GH_TOKEN=$(…)` would hide a failed mint
# (and an empty GH_TOKEN makes gh use the keyring account).
t=$(~/.claude/github-app/get-token.sh) || return 1
export GH_TOKEN="$t"
export GIT_COMMITTER_NAME="claude-dev[bot]"
export GIT_COMMITTER_EMAIL="APP_ID+claude-dev[bot]@users.noreply.github.com"
export GIT_AUTHOR_NAME="claude-dev[bot]"
export GIT_AUTHOR_EMAIL="APP_ID+claude-dev[bot]@users.noreply.github.com"
```

This is sourced when launching Claude Code in dev mode (e.g., the `claude-dev` alias).

### What changes

| Action | Before | After |
|--------|--------|-------|
| `git commit` | Chris Means | claude-dev[bot] (Verified) |
| `gh pr create` | Chris's PAT | App installation token |
| `gh pr merge` | Chris's PAT | App installation token |
| Co-Authored-By trailer | Still included | Still included |

Chris's own commits (outside Claude Code) are unaffected — they continue using his personal git config and PAT.

## Files Created

| Path | Purpose |
|------|---------|
| `claude-dev/github-app/config` | App ID, default Installation ID, the allowed installations (`INSTALLATIONS`), key path (committed) |
| `~/.claude/github-app/claude-dev.pem` | RSA private key (chmod 600, NOT in repo) |
| `claude-dev/github-app/get-token.sh` | Token generation script (chmod 755, committed) |
| `claude-dev/tests/test-github-app-tokens.sh` | Offline tests of which repos each call asks for |
| `claude-dev/.gitignore` | Prevents accidental commit of secrets |

### .gitignore

```
*.pem
*.key
```

## Security

- Private key stored with 600 permissions in `~/.claude/github-app/`
- Installation tokens are short-lived (1 hour) and scoped to the installed repos, or to one repo when asked for one (`get-token.sh OWNER/REPO`, and a push, unless its mint fails and it falls back to `GH_TOKEN`)
- The private key never leaves the workstation
- The app has minimal permissions (Contents + PRs only)
- `.claude/github-app/` is not inside any git repo

## Verification

After setup, verify with:

1. `github-app/get-token.sh` — should print a token starting with `ghs_`
2. `t=$(github-app/get-token.sh) && GH_TOKEN=$t gh api user` — should fail with `gh: Resource not accessible by integration (HTTP 403)`: app tokens can't access the user endpoint, which confirms it's an app token, not a PAT. Only that error counts: any other failure, such as the mint's own error, means `gh` never ran with a token. (With `GH_TOKEN=$(…) gh …`, a failed mint would instead run `gh` as the keyring account and print that user.)
3. `t=$(github-app/get-token.sh) && GH_TOKEN=$t gh api repos/cmeans/mcp-awareness` — should succeed
4. Create a test commit with bot identity, push, check GitHub shows "Verified" badge and bot avatar
