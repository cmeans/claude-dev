#!/usr/bin/env bash
# Generate a short-lived GitHub App installation token. Prints the token to stdout.
# Requires: openssl, curl, jq.
#
# Usage: get-token.sh [OWNER | OWNER/REPO]
#
# The app is installed on more than one account (cmeans, the credential-lockbox org),
# and an installation's token reaches only that account's repos (#35). So the
# installation is chosen by the owner of the repo being worked on:
#   1. the argument, if given;
#   2. else $GH_APP_OWNER;
#   3. else the owner (and repo) of `origin` in the current directory, if it's on github.com;
#   4. else the configured INSTALLATION_ID (the cmeans installation), as before.
# An owner is looked up with the app's JWT (GET /repos/{owner}/{repo}/installation, or
# /orgs/{owner}/installation then /users/{owner}/installation) and the id cached in
# ~/.local/state/claude-dev-gh/installations (owner and id only, no token).
# An owner the app isn't installed for is an error when it was asked for (1, 2); when it
# only came from `origin` (3: an upstream clone, say), the configured installation is used,
# with a warning on stderr.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/config"

# Expand tilde in PRIVATE_KEY path
PRIVATE_KEY="${PRIVATE_KEY/#\~/$HOME}"

if [[ ! -f "$PRIVATE_KEY" ]]; then
  echo "Error: Private key not found at $PRIVATE_KEY" >&2
  exit 1
fi

API="https://api.github.com"
CACHE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/claude-dev-gh"
CACHE="$CACHE_DIR/installations"

# --- Which owner -------------------------------------------------------------
target="${1:-${GH_APP_OWNER:-}}"
explicit=1
if [[ -z "$target" ]]; then
  explicit=0
  url="$(git remote get-url origin 2>/dev/null || true)"
  # git@github.com:o/r(.git), ssh://git@github.com/o/r(.git), https://github.com/o/r(.git)
  if [[ "$url" =~ ^(git@github\.com:|ssh://git@github\.com/|https://github\.com/)([^/]+)/([^/]+)$ ]]; then
    target="${BASH_REMATCH[2]}/${BASH_REMATCH[3]%.git}"
  fi
fi

owner="" repo=""
if [[ -n "$target" ]]; then
  owner="${target%%/*}"
  [[ "$target" == */* ]] && repo="${target#*/}"
  # GitHub's own rules: an owner is 1-39 letters, digits or hyphens; a repo name
  # letters, digits, '.', '_', '-'. Anything else never reaches a URL.
  if ! [[ "$owner" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,38})$ ]] \
     || { [[ -n "$repo" ]] && ! [[ "$repo" =~ ^[A-Za-z0-9._-]{1,100}$ ]]; }; then
    if (( explicit )); then
      echo "Error: not an owner or owner/repo: $target" >&2
      exit 1
    fi
    owner="" repo=""
  fi
fi
owner_key="$(printf '%s' "$owner" | tr '[:upper:]' '[:lower:]')"

# --- JWT ---------------------------------------------------------------------
b64url() { openssl base64 -e -A | tr '+/' '-_' | tr -d '='; }
NOW=$(date +%s)
IAT=$((NOW - 60))       # 60 seconds in the past to account for clock drift
EXP=$((NOW + 600))      # 10 minute expiry (max allowed)
HEADER=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
PAYLOAD=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' "$IAT" "$EXP" "$APP_ID" | b64url)
SIGNATURE=$(printf '%s.%s' "$HEADER" "$PAYLOAD" | \
  openssl dgst -sha256 -sign "$PRIVATE_KEY" -binary | b64url)
JWT="${HEADER}.${PAYLOAD}.${SIGNATURE}"

# api METHOD PATH: prints the body, then the HTTP status on a last line of its own.
api() {
  curl -sS --max-time 20 -X "$1" -w '\n%{http_code}' \
    -H "Authorization: Bearer $JWT" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "$API$2"
}
status_of() { printf '%s\n' "$1" | tail -n 1; }
body_of() { printf '%s\n' "$1" | sed '$d'; }

# --- Which installation ------------------------------------------------------
cache_get() {
  [[ -f "$CACHE" ]] || return 1
  awk -v o="$owner_key" '$1 == o && $2 ~ /^[0-9]+$/ { print $2; found=1; exit } END { exit !found }' "$CACHE"
}
cache_put() {
  (umask 077 && mkdir -p "$CACHE_DIR") || return 0
  local tmp
  tmp="$(mktemp "$CACHE.XXXXXX")" || return 0
  { if [[ -f "$CACHE" ]]; then awk -v o="$owner_key" '$1 != o' "$CACHE"; fi
    printf '%s %s\n' "$owner_key" "$1"; } > "$tmp" || { rm -f "$tmp"; return 0; }
  mv "$tmp" "$CACHE" || rm -f "$tmp"
}
cache_drop() {
  [[ -f "$CACHE" ]] || return 0
  local tmp
  tmp="$(mktemp "$CACHE.XXXXXX")" || return 0
  awk -v o="$owner_key" '$1 != o' "$CACHE" > "$tmp" || { rm -f "$tmp"; return 0; }
  mv "$tmp" "$CACHE" || rm -f "$tmp"
}

# lookup: the installation id for $owner (and $repo), from GitHub. Exit 2 when the app
# isn't installed there (404 everywhere), 1 on any other failure.
lookup() {
  local r p
  local -a paths=()
  [[ -n "$repo" ]] && paths+=("/repos/$owner/$repo/installation")
  paths+=("/orgs/$owner/installation" "/users/$owner/installation")
  for p in "${paths[@]}"; do
    r="$(api GET "$p")" || { echo "Error: GitHub unreachable looking up $owner's installation" >&2; return 1; }
    case "$(status_of "$r")" in
      200) body_of "$r" | jq -er '.id | select(type == "number")' && return 0
           echo "Error: no installation id in GitHub's answer for $owner" >&2; return 1 ;;
      404) continue ;;
      *)   echo "Error: looking up $owner's installation: HTTP $(status_of "$r")" >&2
           body_of "$r" >&2; return 1 ;;
    esac
  done
  return 2
}

not_installed_msg() {
  local slug
  slug="$(body_of "$(api GET /app 2>/dev/null || true)" | jq -r '.slug // empty' 2>/dev/null || true)"
  echo "the GitHub App (APP_ID $APP_ID) isn't installed for $owner${slug:+: install it at https://github.com/apps/$slug/installations/new}"
}

installation="" from_cache=0
if [[ -n "$owner" ]]; then
  if installation="$(cache_get)"; then
    from_cache=1
  else
    rc=0; installation="$(lookup)" || rc=$?
    if (( rc == 2 )); then
      if (( explicit )); then
        echo "Error: $(not_installed_msg)" >&2
        exit 1
      fi
      echo "Warning: $(not_installed_msg); using the configured installation" >&2
      installation=""
    elif (( rc != 0 )); then
      exit 1
    else
      cache_put "$installation"
    fi
  fi
fi
[[ -n "$installation" ]] || installation="$INSTALLATION_ID"

# --- Mint --------------------------------------------------------------------
# mint ID: the token on stdout; on failure, GitHub's status and answer on stderr.
mint() {
  local r
  r="$(api POST "/app/installations/$1/access_tokens")" || return 1
  if [[ "$(status_of "$r")" == 201 ]]; then
    body_of "$r" | jq -er '.token | select(type == "string" and length > 0)'
  else
    echo "Minting for installation $1: HTTP $(status_of "$r")" >&2
    body_of "$r" >&2
    return 1
  fi
}

TOKEN="$(mint "$installation")" || TOKEN=""
if [[ -z "$TOKEN" && "$from_cache" == 1 ]]; then
  # A cached id can go stale (the app reinstalled): look it up once more.
  cache_drop
  rc=0; installation="$(lookup)" || rc=$?
  if (( rc == 0 )); then
    cache_put "$installation"
    TOKEN="$(mint "$installation")" || TOKEN=""
  fi
fi

if [[ -z "$TOKEN" ]]; then
  echo "Error: Failed to get an installation token for installation $installation${owner:+ ($owner)}" >&2
  exit 1
fi

echo "$TOKEN"
