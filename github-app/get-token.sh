#!/usr/bin/env bash
# Generate a short-lived GitHub App installation token. Prints the token to stdout.
# Requires: openssl, curl 7.55+ (for -H @-), jq.
#
# Usage: get-token.sh [OWNER | OWNER/REPO]
#
# OWNER/REPO gives a token for that repo only. OWNER, or no argument, gives one for every
# repo the app can reach on that account: ask for it only for work across repos (#38).
#
# The app is installed on more than one account (cmeans, the credential-lockbox org),
# and an installation's token reaches only that account's repos (#35). So the
# installation is chosen by the owner of the repo being worked on:
#   1. the argument, if given;
#   2. else $GH_APP_OWNER (the same two forms);
#   3. else the owner of `origin` in the current directory, if it's on github.com;
#   4. else the configured INSTALLATION_ID (the cmeans installation), as before.
# The owner must be one of config's INSTALLATIONS (owner:id pairs). The app is public,
# so any account can install it; an unlisted owner gets no token. An unlisted owner is
# an error when it was asked for (1, 2); when it only came from `origin` (an upstream
# clone, say), the configured installation is used, with a warning on stderr.
set -euo pipefail
export LC_ALL=C   # the name checks below are ASCII-only

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/config"

# Expand tilde in PRIVATE_KEY path
PRIVATE_KEY="${PRIVATE_KEY/#\~/$HOME}"

for tool in openssl curl jq; do
  command -v "$tool" >/dev/null || { echo "Error: $tool is required" >&2; exit 1; }
done

if [[ ! -f "$PRIVATE_KEY" ]]; then
  echo "Error: Private key not found at $PRIVATE_KEY" >&2
  exit 1
fi

# --- Which owner -------------------------------------------------------------
target="${1:-${GH_APP_OWNER:-}}"
explicit=1
if [[ -z "$target" ]]; then
  explicit=0
  url="$(git remote get-url origin 2>/dev/null || true)"
  url_lc="$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')"
  # git@github.com:o/r, ssh://git@github.com[:22]/o/r, https://[user@]github.com/o/r,
  # each with an optional .git and trailing slash.
  re='^(git@github\.com:/?|ssh://git@github\.com(:22)?/|https://([^@/]+@)?github\.com/)([A-Za-z0-9-]+)/[^/]+/?$'
  if [[ "$url_lc" =~ $re ]]; then
    target="${BASH_REMATCH[4]}"
  elif [[ "$url_lc" == *github.com* ]]; then
    echo "Warning: can't read the owner from origin (${url/:\/\/*@/://}); using the configured installation" >&2
  fi
fi

owner="${target%%/*}" repo=""
if [[ -n "$target" ]]; then
  if [[ "$target" == */* ]]; then
    repo="${target#*/}"
    repo="${repo%.git}"   # as in a clone URL; no repo's name ends in .git
  fi
  # GitHub's rules: an owner is 1-39 letters, digits or hyphens; a repo name letters,
  # digits, '.', '_', '-', and never '.' or '..'.
  if ! [[ "$owner" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}$ ]] \
     || { [[ "$target" == */* ]] && { ! [[ "$repo" =~ ^[A-Za-z0-9._-]{1,100}$ ]] || [[ "$repo" == . || "$repo" == .. ]]; }; }; then
    echo "Error: not an owner or owner/repo: $target" >&2
    exit 1
  fi
fi
owner_lc="$(printf '%s' "$owner" | tr '[:upper:]' '[:lower:]')"

# --- Which installation ------------------------------------------------------
installation="" source_var="INSTALLATION_ID"
if [[ -n "$owner" ]]; then
  for pair in ${INSTALLATIONS:-}; do
    o="$(printf '%s' "${pair%%:*}" | tr '[:upper:]' '[:lower:]')"
    [[ "$o" == "$owner_lc" ]] || continue
    if ! [[ "${pair#*:}" =~ ^[0-9]+$ ]]; then
      echo "Error: github-app/config's INSTALLATIONS lists $owner, but its id isn't a number: $pair" >&2
      exit 1
    fi
    installation="${pair#*:}" source_var="INSTALLATIONS"
    break
  done
  if [[ -z "$installation" ]]; then
    msg="$owner isn't in github-app/config's INSTALLATIONS (the owners this bot may get a token for)"
    if (( explicit )); then
      echo "Error: $msg" >&2
      exit 1
    fi
    echo "Warning: $msg; using the configured installation" >&2
  fi
fi
[[ -n "$installation" ]] || installation="$INSTALLATION_ID"

# --- JWT and mint ------------------------------------------------------------
b64url() { openssl base64 -e -A | tr '+/' '-_' | tr -d '='; }
NOW=$(date +%s)
IAT=$((NOW - 60))       # 60 seconds in the past to account for clock drift
EXP=$((NOW + 600))      # 10 minute expiry (max allowed)
HEADER=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
PAYLOAD=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' "$IAT" "$EXP" "$APP_ID" | b64url)
SIGNATURE=$(printf '%s.%s' "$HEADER" "$PAYLOAD" | \
  openssl dgst -sha256 -sign "$PRIVATE_KEY" -binary | b64url)
JWT="${HEADER}.${PAYLOAD}.${SIGNATURE}"

# A repo limits the token to that repo. Its name passed the check above, so it needs no
# JSON escaping. (The array is never empty: bash before 4.4 refuses to expand one under -u.)
request=(-X POST)
[[ -z "$repo" ]] || request+=(-H "Content-Type: application/json" --data "{\"repositories\":[\"$repo\"]}")

# The JWT goes to curl on stdin (-H @-), never as an argument. printf is a bash builtin, so
# the JWT isn't in a command line there either. curl is last, so its failure is the pipe's.
RESPONSE=$(printf 'Authorization: Bearer %s\n' "$JWT" | \
  curl -sS --max-time 20 "${request[@]}" -w '\n%{http_code}' \
  -H @- \
  -H "Accept: application/vnd.github+json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  "https://api.github.com/app/installations/${installation}/access_tokens") || {
  echo "Error: GitHub unreachable minting a token for installation $installation" >&2
  exit 1
}
STATUS="$(printf '%s\n' "$RESPONSE" | tail -n 1)"
BODY="$(printf '%s\n' "$RESPONSE" | sed '$d')"
TOKEN="$(printf '%s\n' "$BODY" | jq -r '.token // empty' 2>/dev/null || true)"

if [[ "$STATUS" != 201 || -z "$TOKEN" ]]; then
  # Name the owner only when the installation is that owner's: an unlisted owner from
  # `origin` fell back to the configured installation, which isn't theirs.
  label=""
  [[ "$source_var" == INSTALLATIONS ]] && label=" ($owner${repo:+/$repo})"
  echo "Error: Failed to get an installation token for installation $installation$label: HTTP $STATUS" >&2
  if [[ "$STATUS" == 201 ]]; then
    # A 201 body holds a token: never print it (stderr can land in a transcript).
    echo "The response held no readable token (body not shown: it may contain one)." >&2
  else
    echo "$BODY" >&2
  fi
  if [[ "$STATUS" == 404 ]]; then
    echo "If the app was reinstalled, its installation id changed: update $source_var in github-app/config (a reinstall on cmeans changes both INSTALLATION_ID and its INSTALLATIONS entry)." >&2
  fi
  if [[ "$STATUS" == 422 && -n "$repo" ]]; then
    echo "Either the app isn't installed on $owner/$repo, or that isn't the repo's current name." >&2
  fi
  exit 1
fi

echo "$TOKEN"
