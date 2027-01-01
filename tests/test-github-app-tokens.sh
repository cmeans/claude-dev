#!/usr/bin/env bash
# Tests for github-app/get-token.sh and git-credential-bot-token.sh: which repos each
# call asks GitHub for. Offline: a fake curl records the request and answers it, and the
# key is a throwaway made here. Needs bash, openssl, jq and git.
#
# Usage: tests/test-github-app-tokens.sh
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/app" "$T/bin" "$T/norepo" "$T/clone"
cp "$ROOT/github-app/get-token.sh" "$ROOT/github-app/git-credential-bot-token.sh" "$T/app/"
openssl genrsa -out "$T/key.pem" 2048 2>/dev/null
cat >"$T/app/config" <<EOF
APP_ID=1
INSTALLATION_ID=100
INSTALLATIONS="cmeans:100 other-org:200"
PRIVATE_KEY=$T/key.pem
EOF

# The fake curl: saves its arguments, standard input, request body and URL, then replies
# with $FAKE_STATUS. The token names what was asked for, so a caller's output shows it.
cat >"$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$FAKE_DIR/args"
cat >"$FAKE_DIR/stdin"
body="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -d|--data|--data-raw|--data-binary) body="$2"; shift ;;
    -H|-w|-X|--max-time) shift ;;
    https://*) url="$1" ;;
  esac
  shift
done
printf '%s' "$body" >"$FAKE_DIR/body"
printf '%s' "$url" >"$FAKE_DIR/url"
if [ "${FAKE_STATUS:-201}" = 201 ]; then
  scope=wide
  [ -n "$body" ] && scope="only-$(printf '%s' "$body" | jq -r '.repositories | join("+")')"
  printf '{"token":"fake_%s"}\n201' "$scope"
else
  printf '{"message":"fake failure"}\n%s' "$FAKE_STATUS"
fi
EOF
chmod +x "$T/bin/curl"
export FAKE_DIR="$T"
export PATH="$T/bin:$PATH"
unset GH_APP_OWNER GH_TOKEN FAKE_STATUS
# Set by a git hook, say, these would point this script's git calls at the real repo.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR

pass=0 fail=0
is() { # name, expected, actual
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"
  fi
}
has() { # name, text, actual
  case "$3" in
    *"$2"*) pass=$((pass + 1)) ;;
    *) fail=$((fail + 1)); printf 'FAIL: %s\n  expected to contain: %s\n  actual: %s\n' "$1" "$2" "$3" ;;
  esac
}
reset() { rm -f "$T/args" "$T/stdin" "$T/body" "$T/url"; }
token() { reset; (cd "$T/norepo" && "$T/app/get-token.sh" "$@" 2>&1); }
helper() { # path
  reset
  printf 'protocol=https\nhost=github.com\npath=%s\n\n' "$1" | (cd "$T/norepo" && "$T/app/git-credential-bot-token.sh" get 2>&1)
}

# --- get-token.sh: a repo gives a one-repo token
is "owner/repo" "fake_only-mcp-awareness" "$(token cmeans/mcp-awareness)"
is "owner/repo: body" '{"repositories":["mcp-awareness"]}' "$(cat "$T/body")"
has "owner/repo: JSON content type" "Content-Type: application/json" "$(cat "$T/args")"
has "owner/repo: header on stdin" "Authorization: Bearer " "$(cat "$T/stdin")"
is "owner/repo: no JWT in the arguments" "0" "$(grep -c 'eyJ' "$T/args")"
is "another owner's repo" "fake_only-app" "$(token other-org/app)"
has "another owner's repo: its installation" "/installations/200/" "$(cat "$T/url")"
is "a .git suffix is dropped" "fake_only-app" "$(token cmeans/app.git)"
is "dots, dashes, underscores" "fake_only-a.b_c-d" "$(token cmeans/a.b_c-d)"
is "GH_APP_OWNER with a repo" "fake_only-app" "$(GH_APP_OWNER=cmeans/app token)"

# --- get-token.sh: an owner alone, or nothing, stays wide
is "owner alone" "fake_wide" "$(token cmeans)"
is "owner alone: no body" "" "$(cat "$T/body")"
is "no argument, no origin" "fake_wide" "$(token)"
is "GH_APP_OWNER alone" "fake_wide" "$(GH_APP_OWNER=other-org token)"
git -C "$T/clone" init -q
git -C "$T/clone" remote add origin https://github.com/other-org/app.git
reset
is "no argument in a clone" "fake_wide" "$(cd "$T/clone" && "$T/app/get-token.sh" 2>&1)"
has "no argument in a clone: the origin's installation" "/installations/200/" "$(cat "$T/url")"

# --- get-token.sh: refusals never reach GitHub, and a failed narrow mint is an error
for bad in cmeans/ cmeans/.. cmeans/a/b 'cmeans/a"b' cmeans/.git; do
  has "refuses $bad" "not an owner or owner/repo" "$(token "$bad")"
  is "refuses $bad: no request" "no" "$([ -e "$T/url" ] && echo yes || echo no)"
done
out="$(FAKE_STATUS=422 token cmeans/nope)"; rc=$?
is "422 exits 1" "1" "$rc"
has "422 names the repo" "(cmeans/nope): HTTP 422" "$out"
has "422 says what to check" "isn't installed on cmeans/nope" "$out"
case "$out" in *fake_*) is "422 gives no token" "none" "$out" ;; *) pass=$((pass + 1)) ;; esac

# --- The credential helper: each push gets its own repo's token
is "push" "username=x-access-token
password=fake_only-app" "$(helper other-org/app.git)"
is "push to a wiki uses its repo" "username=x-access-token
password=fake_only-app" "$(helper cmeans/app.wiki.git)"
export GH_TOKEN=session
is "push: its repo's token wins over GH_TOKEN" "username=x-access-token
password=fake_only-app" "$(helper cmeans/app.git)"
out="$(FAKE_STATUS=422 helper cmeans/nope.git)"
has "a failed mint falls back to GH_TOKEN" "password=session" "$out"
has "a failed mint says so" "can't mint a token for cmeans/nope" "$out"
has "a failed mint says what to check" "isn't the repo's current name" "$out"
is "an unlisted owner falls back quietly" "username=x-access-token
password=session" "$(helper stranger/app.git)"

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
