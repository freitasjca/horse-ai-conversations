#!/usr/bin/env bash
# ===========================================================================
#  live-curl.sh — horse-ai-conversations live transport gate  (CrossSocket / FPC)
#  Builds HorseAIConversationsDemo.lpr against CrossSocket, starts it, fires
#  fifteen curl probes covering conversation CRUD, ownership enforcement, and
#  stream lifecycle + cancellation ownership, then runs a 20-request
#  concurrency smoke.
#
#  Usage:
#    tests/live-curl.sh
#    HORSE_DIR=... DCS_DIR=... CS_PROVIDER_DIR=... tests/live-curl.sh
#
#  Environment (all optional):
#    FPC              compiler binary          default /usr/local/fpc-trunk/bin/fpc
#    HORSE_DIR        Horse checkout           default <repos>/horse
#    HORSE_AI_DIR     horse-ai checkout        default <repos>/horse-ai
#    HORSE_SESSION_DIR horse-session checkout  default <repos>/horse-session
#    DCS_DIR          Delphi-Cross-Socket      default <repos>/Delphi-Cross-Socket
#    CS_PROVIDER_DIR  horse-provider-cs        default <repos>/horse-provider-crosssocket
#    LAZARUS_DIR      Lazarus source tree      used to find LazUtils/Masks
#    PORT             listen port              default 19097
#    OUT              temp dir for build artefacts
#
#  Exit codes:
#    0  gate passed
#    1  gate failed (probe mismatch, build error, server crash)
#    2  skipped (prerequisite missing — not a failure)
#
#  Build requirements (from Delphi-Cross-Socket/BUILDING-FPC.md):
#    * FPC 3.3.1 trunk — zLib.inc uses {$MODESWITCH FUNCTIONREFERENCES} absent in 3.2.2
#    * LazUtils source for Utils.IOUtils' Masks dependency
#    * -Fi$DCS_DIR for zLib.inc (lives at DCS root, not under Net/)
#    * -Sc for C-style assignment operators in lazutf8.pas
# ===========================================================================
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$HERE/.." && pwd)
REPOS=$(dirname "$REPO_ROOT")

FPC=${FPC:-/usr/local/fpc-trunk/bin/fpc}
HORSE_DIR=${HORSE_DIR:-$REPOS/horse}
HORSE_AI_DIR=${HORSE_AI_DIR:-$REPOS/horse-ai}
HORSE_SESSION_DIR=${HORSE_SESSION_DIR:-$REPOS/horse-session}
DCS_DIR=${DCS_DIR:-$REPOS/Delphi-Cross-Socket}
CS_PROVIDER_DIR=${CS_PROVIDER_DIR:-$REPOS/horse-provider-crosssocket}
PORT=${PORT:-19097}
OUT=${OUT:-$(mktemp -d /tmp/horse-ai-conversations-live.XXXXXX)}
PROGRAM="$HERE/HorseAIConversationsDemo.lpr"

PASSES=0
FAILS=0
LAST_BODY=""

# ── helpers ───────────────────────────────────────────────────────────────────
fail() {
  echo
  echo "--- server log ---"
  cat "$OUT/server.log" 2>/dev/null
  echo
  echo " LIVE GATE FAILED — $1"
  echo " (artifacts: $OUT)"
  exit 1
}
skip() { echo " SKIP — $1"; exit 2; }

# probe <label> <want-status> <want-body-substr> [curl-args...] <URL>
# Sets LAST_BODY to the response body. Updates PASSES / FAILS in the caller's scope.
probe() {
  local label="$1" want_status="$2" want_body="$3"
  shift 3
  local body_file="$OUT/probe-${label}.txt"
  local actual_status actual_body ok=1
  actual_status=$(curl -s -S -w '%{http_code}' -o "$body_file" "$@" 2>/dev/null | tr -d '\r')
  actual_body=$(cat "$body_file" 2>/dev/null | tr -d '\r')
  LAST_BODY="$actual_body"
  if [ "$actual_status" != "$want_status" ]; then
    echo "  FAIL $label — HTTP $actual_status (want $want_status)  body: $actual_body"
    ok=0
  elif ! printf '%s' "$actual_body" | grep -qF "$want_body"; then
    echo "  FAIL $label — body '$actual_body' does not contain '$want_body'"
    ok=0
  else
    echo "  PASS $label"
  fi
  if [ "$ok" -eq 1 ]; then PASSES=$((PASSES+1)); else FAILS=$((FAILS+1)); fi
}

# check_jwt_format <label> <token-string>
# A valid JWT has exactly 2 dots (3 base64url segments).
check_jwt_format() {
  local label="$1" token="$2"
  local dots
  dots=$(printf '%s' "$token" | tr -cd '.' | wc -c)
  if [ "$dots" -eq 2 ]; then
    echo "  PASS $label (JWT: ${#token} chars)"
    PASSES=$((PASSES+1))
  else
    echo "  FAIL $label — not a 3-segment JWT: '${token:0:60}'"
    FAILS=$((FAILS+1))
  fi
}

# ── prerequisite checks ───────────────────────────────────────────────────────
[ -x "$FPC" ]                                             || skip "no compiler at $FPC (set FPC= to trunk; 3.2.2 cannot compile DCS)"
[ -f "$HORSE_DIR/src/Horse.pas" ]                         || skip "no Horse at $HORSE_DIR (set HORSE_DIR=)"
[ -f "$HORSE_AI_DIR/src/Horse.AI.Types.pas" ]             || skip "no horse-ai at $HORSE_AI_DIR (set HORSE_AI_DIR=)"
[ -f "$HORSE_SESSION_DIR/src/Horse.Session.Types.pas" ]   || skip "no horse-session at $HORSE_SESSION_DIR (set HORSE_SESSION_DIR=)"
[ -d "$DCS_DIR/Net" ]                                     || skip "no CrossSocket at $DCS_DIR (set DCS_DIR=)"
[ -d "$CS_PROVIDER_DIR/src" ]                             || skip "no CS provider at $CS_PROVIDER_DIR (set CS_PROVIDER_DIR=)"
[ -f "$REPO_ROOT/src/Horse.AI.Conversations.pas" ]        || skip "no horse-ai-conversations src at $REPO_ROOT/src"
[ -f "$PROGRAM" ]                                         || fail "no demo program at $PROGRAM"
command -v curl >/dev/null 2>&1                           || skip "curl not installed"

# ── derive RTL path ───────────────────────────────────────────────────────────
FPC_VER=$("$FPC" -iV)
FPC_TARGET="$("$FPC" -iTP)-$("$FPC" -iTO)"
FPC_UNITS=""
for c in \
  "$(dirname "$(dirname "$FPC")")/lib/fpc/$FPC_VER/units/$FPC_TARGET" \
  "/usr/local/fpc-trunk/lib/fpc/$FPC_VER/units/$FPC_TARGET" \
  "/usr/lib/x86_64-linux-gnu/fpc/$FPC_VER/units/$FPC_TARGET" \
  "/usr/lib/fpc/$FPC_VER/units/$FPC_TARGET"; do
  if [ -f "$c/rtl/system.ppu" ]; then FPC_UNITS="$c"; break; fi
done
[ -n "$FPC_UNITS" ] || skip "no RTL for fpc $FPC_VER ($FPC_TARGET) — set FPC_UNITS="

# ── LazUtils for DCS Utils.IOUtils (Masks dependency) ────────────────────────
MASKS_DIR=""
if [ -z "$MASKS_DIR" ]; then
  _m=$(find "$FPC_UNITS" -maxdepth 2 -name 'masks.ppu' -print -quit 2>/dev/null)
  [ -n "$_m" ] && MASKS_DIR=$(dirname "$_m")
fi
if [ -z "$MASKS_DIR" ]; then
  for _c in \
    ${LAZARUS_DIR:+"$LAZARUS_DIR/components/lazutils"} \
    /usr/share/lazarus/*/components/lazutils \
    /usr/lib/lazarus/*/components/lazutils \
    /usr/local/share/lazarus/components/lazutils; do
    # shellcheck disable=SC2086
    for _d in $_c; do
      if [ -f "$_d/masks.pas" ]; then MASKS_DIR="$_d"; break 2; fi
    done
  done
fi
[ -n "$MASKS_DIR" ] || skip "no LazUtils (Masks) found — DCS needs it; install lazarus or set LAZARUS_DIR="

LIB_PATHS=()
for d in /usr/lib/x86_64-linux-gnu /lib/x86_64-linux-gnu; do
  [ -d "$d" ] && LIB_PATHS+=("-Fl$d")
done
mkdir -p "$OUT"

# ── build ─────────────────────────────────────────────────────────────────────
echo "=== horse-ai-conversations live gate (CrossSocket / FPC) ==="
echo "compiler:    $FPC  $FPC_VER ($FPC_TARGET)"
echo "horse:       $HORSE_DIR"
echo "horse-ai:    $HORSE_AI_DIR"
echo "session:     $HORSE_SESSION_DIR"
echo "dcs:         $DCS_DIR"
echo "cs-prov:     $CS_PROVIDER_DIR"
echo "ai-convs:    $REPO_ROOT"
echo "masks:       $MASKS_DIR"
echo "port:        $PORT"
echo "out:         $OUT"
echo

echo "--- build ---"
"$FPC" -n -B -MDelphi -O2 -Sc \
  -dHORSE_PROVIDER_CROSSSOCKET \
  "-Fu$FPC_UNITS/*" \
  "-Fu$HORSE_DIR/src" \
  "-Fu$DCS_DIR/Net" \
  "-Fu$DCS_DIR/Utils" \
  "-Fu$DCS_DIR/DelphiToFPC" \
  "-Fu$CS_PROVIDER_DIR/src" \
  "-Fu$HORSE_AI_DIR/src" \
  "-Fu$HORSE_SESSION_DIR/src" \
  "-Fu$REPO_ROOT/src" \
  "-Fu$MASKS_DIR" \
  "-Fu$DCS_DIR/CnPack/Common" \
  "-Fu$DCS_DIR/CnPack/Crypto" \
  "-Fi$DCS_DIR" \
  "-Fi$DCS_DIR/CnPack/Common" \
  "${LIB_PATHS[@]}" \
  "-FU$OUT" "-FE$OUT" \
  "$PROGRAM" > "$OUT/build.log" 2>&1
BUILD_RC=$?
if [ "$BUILD_RC" -ne 0 ]; then
  echo "Build FAILED (fpc exit $BUILD_RC):"
  tail -30 "$OUT/build.log"
  fail "build failed — see $OUT/build.log"
fi
echo "build ok"

EXE="$OUT/HorseAIConversationsDemo"
[ -x "$EXE" ] || fail "demo binary not found at $EXE"

# ── start server ──────────────────────────────────────────────────────────────
echo
echo "--- start server ---"
PORT=$PORT "$EXE" > "$OUT/server.log" 2>&1 &
SERVER_PID=$!
trap "kill '$SERVER_PID' 2>/dev/null; wait '$SERVER_PID' 2>/dev/null" EXIT

# Poll /ping with curl — proves the HTTP stack answers, not just the TCP port.
READY=0
for i in $(seq 1 40); do
  PING_STATUS=$(curl -s -o /dev/null -w '%{http_code}' \
    "http://127.0.0.1:${PORT}/ping" 2>/dev/null | tr -d '\r')
  if [ "$PING_STATUS" = "200" ]; then READY=1; break; fi
  sleep 0.5
done
if [ "$READY" -ne 1 ]; then
  echo "Server log:"
  cat "$OUT/server.log"
  fail "server did not answer /ping within 20 s on port $PORT"
fi
echo "server ready (pid $SERVER_PID)"

# ── capture JWTs ──────────────────────────────────────────────────────────────
echo
echo "--- capture JWTs ---"
JWT_ALICE=$(curl -s "http://127.0.0.1:${PORT}/auth/token/alice" 2>/dev/null | tr -d '\r\n')
JWT_BOB=$(curl -s "http://127.0.0.1:${PORT}/auth/token/bob"   2>/dev/null | tr -d '\r\n')

# ── probes ────────────────────────────────────────────────────────────────────
echo
echo "--- probes ---"

probe 'G1-ping' '200' 'pong' \
  "http://127.0.0.1:${PORT}/ping"

check_jwt_format 'G2-alice-jwt' "$JWT_ALICE"
check_jwt_format 'G3-bob-jwt'   "$JWT_BOB"

# Create alice's conversation and capture its id
probe 'G4-create-conv-alice' '201' 'created:' \
  -X POST \
  -H "Authorization: Bearer $JWT_ALICE" \
  "http://127.0.0.1:${PORT}/conversations"
ALICE_CONV="${LAST_BODY#created:}"

# Unauthenticated create must be refused
probe 'G5-create-conv-noauth' '401' 'Unauthorized' \
  -X POST \
  "http://127.0.0.1:${PORT}/conversations"

# Alice can read her own conversation; body shows her as owner
probe 'G6-get-conv-alice' '200' 'owner:alice' \
  -H "Authorization: Bearer $JWT_ALICE" \
  "http://127.0.0.1:${PORT}/conversations/$ALICE_CONV"

# Bob's principal does not own the conversation — expect 404
probe 'G7-get-conv-bob' '404' 'not-found' \
  -H "Authorization: Bearer $JWT_BOB" \
  "http://127.0.0.1:${PORT}/conversations/$ALICE_CONV"

# Alice can append a message to her conversation
probe 'G8-append-msg-alice' '200' 'appended' \
  -X POST \
  -H "Authorization: Bearer $JWT_ALICE" \
  "http://127.0.0.1:${PORT}/conversations/$ALICE_CONV/messages"

# Alice starts a stream; capture the stream id
probe 'G9-start-stream-alice' '201' 'stream:' \
  -X POST \
  -H "Authorization: Bearer $JWT_ALICE" \
  "http://127.0.0.1:${PORT}/conversations/$ALICE_CONV/streams"
STREAM_ID="${LAST_BODY#stream:}"

# Bob tries to cancel alice's stream — must be 403 (ownership mismatch)
probe 'G10-cancel-stream-bob' '403' 'Forbidden' \
  -X DELETE \
  -H "Authorization: Bearer $JWT_BOB" \
  "http://127.0.0.1:${PORT}/streams/$STREAM_ID"

# Alice cancels her own stream — must succeed
probe 'G11-cancel-stream-alice' '200' 'cancelled' \
  -X DELETE \
  -H "Authorization: Bearer $JWT_ALICE" \
  "http://127.0.0.1:${PORT}/streams/$STREAM_ID"

# Double-cancel: stream entry was removed after the first cancel — 404
probe 'G12-cancel-stream-gone' '404' 'not-found' \
  -X DELETE \
  -H "Authorization: Bearer $JWT_ALICE" \
  "http://127.0.0.1:${PORT}/streams/$STREAM_ID"

# Bob tries to start a stream on alice's conversation — 404 (ownership mismatch)
probe 'G13-start-stream-bob-conv' '404' 'not-found' \
  -X POST \
  -H "Authorization: Bearer $JWT_BOB" \
  "http://127.0.0.1:${PORT}/conversations/$ALICE_CONV/streams"

# Unauthenticated delete must be refused
probe 'G14-delete-conv-noauth' '401' 'Unauthorized' \
  -X DELETE \
  "http://127.0.0.1:${PORT}/conversations/$ALICE_CONV"

# Alice deletes her own conversation
probe 'G15-delete-conv-alice' '200' 'deleted' \
  -X DELETE \
  -H "Authorization: Bearer $JWT_ALICE" \
  "http://127.0.0.1:${PORT}/conversations/$ALICE_CONV"

# ── concurrency smoke ─────────────────────────────────────────────────────────
SMOKE_N=20
echo
echo "--- SMOKE: $SMOKE_N parallel POST /conversations with JWT_ALICE ---"
printf '%s\n' $(seq 1 $SMOKE_N) | \
  JWT_ALICE="$JWT_ALICE" PORT="$PORT" \
  xargs -P "$SMOKE_N" -I{} \
  sh -c 'curl -sS -w "%{http_code}\n" -o /dev/null \
    -X POST \
    -H "Authorization: Bearer $JWT_ALICE" \
    "http://127.0.0.1:${PORT}/conversations" 2>/dev/null' \
  > "$OUT/smoke.txt" 2>&1
SMOKE_201=$(grep -c '^201$' "$OUT/smoke.txt" 2>/dev/null)
SMOKE_201=${SMOKE_201:-0}
if [ "$SMOKE_201" -eq "$SMOKE_N" ]; then
  echo "  PASS SMOKE ($SMOKE_201/$SMOKE_N parallel POST /conversations returned 201)"
  PASSES=$((PASSES+1))
else
  echo "  FAIL SMOKE ($SMOKE_201/$SMOKE_N returned 201; results follow)"
  cat "$OUT/smoke.txt"
  FAILS=$((FAILS+1))
fi

probe 'SMOKE-POST' '200' 'pong' \
  "http://127.0.0.1:${PORT}/ping"

# ── summary ───────────────────────────────────────────────────────────────────
echo
echo "--- server log ---"
cat "$OUT/server.log"
echo

TOTAL=$((PASSES + FAILS))
if [ "$FAILS" -gt 0 ]; then
  echo "==========================================================================="
  echo " LIVE GATE FAILED   ($PASSES/$TOTAL passed, $FAILS failed)"
  echo "==========================================================================="
  exit 1
fi

echo "==========================================================================="
echo " LIVE GATE PASSED   ($PASSES/$TOTAL)"
echo "==========================================================================="
exit 0
