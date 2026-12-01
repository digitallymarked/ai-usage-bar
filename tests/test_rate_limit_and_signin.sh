#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
BIN=build/AIUsageBar
[[ -x $BIN ]] || swiftc -O -o $BIN Sources/*.swift -framework Cocoa

PORT=8766
python3 tests/usage_mock.py $PORT & MOCK=$!
W=$(mktemp -d)
trap 'kill $MOCK 2>/dev/null; rm -rf "$W"' EXIT
sleep 0.5

OUT_DIR=${OUT_DIR:-${TMPDIR:-/tmp}}
export AI_USAGE_BAR_CLAUDE_URL=http://127.0.0.1:$PORT/usage
export AI_USAGE_BAR_CODEX_URL=http://127.0.0.1:$PORT/usage
export AI_USAGE_BAR_DEFAULTS_SUITE=ai-usage-bar-test-$$
export AI_USAGE_BAR_BACKOFF_UNIT=1
export AI_USAGE_BAR_CLAUDE_CREDS=$W/claude.json
export CODEX_HOME=$W

count() { curl -s http://127.0.0.1:$PORT/count | python3 -c "import json,sys; print(json.load(sys.stdin).get('$1',0))"; }
reset() { curl -s http://127.0.0.1:$PORT/reset >/dev/null; defaults delete "$AI_USAGE_BAR_DEFAULTS_SUITE" >/dev/null 2>&1 || true; }
claude_creds() {
  python3 - "$1" "$2" "$3" <<PY
import json, sys, time
tok, off, path = sys.argv[1], int(sys.argv[2]), sys.argv[3]
json.dump({"claudeAiOauth": {"accessToken": tok, "refreshToken": "never-used", "expiresAt": int((time.time() + off) * 1000)}}, open(path, "w"))
PY
}
expect() { grep -q -- "$1" <<<"$OUT" || { echo "FAIL: expected '$1'"; exit 1; }; }
expect_not() { ! grep -q -- "$1" <<<"$OUT" || { echo "FAIL: unexpected '$1'"; exit 1; }; }
eq() { [[ "$1" == "$2" ]] || { echo "FAIL: $3 (got $1, want $2)"; exit 1; }; echo "ok: $3 = $1"; }

echo "== 1. Claude 429 with Retry-After: 2s window, no extra hits, then recovery"
reset; claude_creds rl-once-token 3600 $W/claude.json
OUT=$(build/AIUsageBar --simulate claude "$OUT_DIR/state-ratelimited-retryafter.png" "fetch,timer,menu,now,wake,wait:3,timer"); echo "$OUT"
eq "$(count rl-once-token)" 2 "usage hits (1 rate-limited + 1 after window)"
expect "now: attempted=false"; expect "percent=63 status=ok"

echo "== 2. Claude 429 without Retry-After: exponential 2s -> 4s"
reset; claude_creds rl-noheader-token 3600 $W/claude.json
OUT=$(build/AIUsageBar --simulate claude "$OUT_DIR/state-ratelimited-nosnap.png" "fetch,wait:1,timer,wait:2,timer,timer,wait:3,timer,wait:4,timer"); echo "$OUT"
eq "$(count rl-noheader-token)" 3 "usage hits (t=0, t=3 after 2s, t=7 after 4s)"

echo "== 3. last good snapshot stays visible while rate limited"
reset; claude_creds snap-then-rl-token 3600 $W/claude.json
OUT=$(build/AIUsageBar --simulate claude "$OUT_DIR/state-ratelimited-snapshot.png" "fetch,timer,timer,now,menu"); echo "$OUT"
eq "$(count snap-then-rl-token)" 2 "usage hits"
expect "percent=63 status=Rate limited — retrying in"; expect "Refresh now (available in"; expect_not "⚠︎"

echo "== 4. expired token: no network, sign-in item, recovery after re-login"
reset; claude_creds good-token -600 $W/claude.json; claude_creds good-token 3600 $W/valid.json
OUT=$(build/AIUsageBar --simulate claude "$OUT_DIR/state-expired.png" "fetch,timer,menu,now"); echo "$OUT"
eq "$(count good-token)" 0 "usage hits while expired (no token endpoint, no usage call)"
expect "Claude login expired — open Claude Code to refresh it"; expect "Open Claude Code to refresh login…"; expect "Refresh now"
OUT=$(build/AIUsageBar --simulate claude "$OUT_DIR/state-recovered.png" "fetch,copy:$W/valid.json:$W/claude.json,menu"); echo "$OUT"
eq "$(count good-token)" 1 "usage hits after creds became valid"
expect "menu: attempted=true percent=63 status=ok"

echo "== 5. no tokens in creds (logged out): sign-in item"
reset; echo '{"claudeAiOauth":{"scopes":["user:profile"]}}' > $W/claude.json
OUT=$(build/AIUsageBar --simulate claude "$OUT_DIR/state-signedout.png" "fetch"); echo "$OUT"
expect "Not signed in"; expect "Sign in again…"

echo "== 6. 401 from usage endpoint shows reason and sign-in item"
reset; claude_creds bad-token 3600 $W/claude.json
OUT=$(build/AIUsageBar --simulate claude "$OUT_DIR/state-401.png" "fetch"); echo "$OUT"
expect "invalid bearer token"; expect "Sign in again…"

echo "== 7. Codex 429 shares the same backoff"
reset; echo '{"tokens":{"access_token":"rl-noheader-token","account_id":"a"}}' > $W/auth.json
OUT=$(AI_USAGE_BAR_BACKOFF_UNIT=5 build/AIUsageBar --simulate codex "$OUT_DIR/state-codex-ratelimited.png" "fetch,timer,menu,now"); echo "$OUT"
eq "$(count rl-noheader-token)" 1 "codex usage hits"
expect "Rate limited — retrying in"

echo "== 8. backoff persists across restarts"
OUT=$(AI_USAGE_BAR_BACKOFF_UNIT=5 build/AIUsageBar --simulate codex /dev/null "fetch"); echo "$OUT"
eq "$(count rl-noheader-token)" 1 "codex hits after relaunch"
defaults delete "$AI_USAGE_BAR_DEFAULTS_SUITE" >/dev/null 2>&1 || true
echo PASS
