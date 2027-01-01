#!/usr/bin/env bash
# Git credential helper for cmeans-claude-dev[bot].
# On "get" for github.com (or api.github.com), returns a token for the pushed
# repo only, minted by get-token.sh from the path git sends (useHttpPath), or
# $GH_TOKEN when there's no owner/repo path or that mint fails. Stays silent for
# every other host so the normal helper chain (e.g. ``credential.helper=store``)
# can respond for non-GitHub remotes.
#
# Installed as the first entry in the global ``credential.helper`` list by
# activate.sh so it runs before ``store`` — URL-scoped registration alone is
# not enough because the global helper list is consulted first by git's push
# path even for URL-matching lookups.
#
# Why this exists: GitHub's require_last_push_approval ruleset attributes the
# PushEvent to the *authenticating user* of the git push. If git's credential
# store returns a human PAT (e.g. cmeans), that's the last pusher — and if the
# same human approves, GitHub treats it as self-approval and blocks merge.
set -u
export LC_ALL=C   # the path check below is ASCII-only

OP="${1:-}"

# git credentials protocol: read stdin `key=value\n…\n\n`
HOST="" URLPATH=""
while IFS= read -r line && [[ -n "$line" ]]; do
  case "$line" in
    host=*) HOST="${line#host=}" ;;
    path=*) URLPATH="${line#path=}" ;;
  esac
done

# Strip any :port suffix so host matching is consistent.
HOST_ONLY="${HOST%%:*}"

case "$OP" in
  get)
    if [[ "$HOST_ONLY" == "github.com" ]] || [[ "$HOST_ONLY" == "api.github.com" ]]; then
      # $GH_TOKEN reaches only the repos of the owner it was minted for (#35). With
      # credential.useHttpPath (git-global.config), git sends the repo's path, so a push
      # gets a token for that repo alone (#38): one session can push under two owners.
      # If that mint fails, fall back to $GH_TOKEN, as before.
      TOKEN=""
      if [[ "$URLPATH" =~ ^/?([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)/?$ ]]; then
        OWNER="${BASH_REMATCH[1]}"
        # A wiki (<repo>.wiki.git) is pushed with its repo's token.
        REPO="${BASH_REMATCH[2]%.git}"; REPO="${REPO%.wiki}"
        # With an explicit repo, get-token.sh writes nothing to stderr on success, so the
        # combined output is the token alone; on failure it's the error. Nothing touches disk.
        if OUT="$("$(dirname "$0")/get-token.sh" "$OWNER/$REPO" 2>&1 </dev/null)"; then
          TOKEN="${OUT##*$'\n'}"
        elif [[ "$OUT" != *"isn't in github-app/config's INSTALLATIONS"* ]]; then
          # A listed owner whose mint failed: say so, since the fallback token may be for
          # another owner, and the push then refused (unlisted owners stay quiet). The
          # error's first line says what failed, and its last what to check, if it has one.
          WHY="${OUT%%$'\n'*}"
          [[ "$OUT" != *": HTTP 404"* && "$OUT" != *": HTTP 422"* ]] || WHY="$WHY. ${OUT##*$'\n'}"
          echo "bot credential helper: can't mint a token for $OWNER/$REPO ($WHY); trying \$GH_TOKEN" >&2
        fi
      fi
      TOKEN="${TOKEN:-${GH_TOKEN:-}}"
      if [[ -n "$TOKEN" ]]; then
        printf 'username=x-access-token\n'
        printf 'password=%s\n' "$TOKEN"
      fi
    fi
    # Any other host / no token: emit nothing, let the next helper in the
    # chain respond.
    ;;
  store|erase)
    # Never persist the installation token.
    :
    ;;
esac
