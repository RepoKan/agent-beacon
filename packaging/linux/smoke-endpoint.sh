#!/bin/sh
# The Linux counterpart of packaging/macos/smoke-endpoint.sh: the endpoint smoke assertions that
# need no launchd. Like the macOS script, this is a real user-mode install into a temporary HOME
# plus a hook round trip and an uninstall -- not a dry run -- so the launchd plist bookkeeping is
# the only part of that script left behind on macOS.
#
# The install pins the supervised backend (`--service none`) so the run is the same on every Linux
# host: one that writes unit files and one that does not would otherwise take different paths here,
# and the systemd unit lifecycle already has its own test in packaging/linux/smoke-systemd.sh. The
# service definition this asserts on is therefore the supervised pidfile, and the assertions that
# need a scheduler say they were skipped instead of quietly passing.
set -eu

if [ "$(uname -s)" != "Linux" ]; then
  echo "SKIP: the Linux endpoint smoke test needs Linux and did not run on $(uname -s)." >&2
  echo "SKIP: a skip is not a pass; nothing was verified here." >&2
  echo "SKIP: on macOS, run sh packaging/macos/smoke-endpoint.sh instead." >&2
  exit 77
fi

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
TMP_DIR="$(mktemp -d)"
ORIGINAL_HOOKS="$TMP_DIR/hooks.bin.original"
HOOKS_BIN="$ROOT_DIR/cli/beacon/internal/embedded/hooks.bin"

cleanup() {
  if [ -f "$ORIGINAL_HOOKS" ]; then
    cp "$ORIGINAL_HOOKS" "$HOOKS_BIN"
    chmod 644 "$HOOKS_BIN"
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT INT TERM

cp "$HOOKS_BIN" "$ORIGINAL_HOOKS"

BIN_DIR="$TMP_DIR/bin"
HOME_DIR="$TMP_DIR/home"
LOG_PATH="$TMP_DIR/runtime.jsonl"
COLLECTOR_BIN="$BIN_DIR/beacon-otelcol"
BEACON_BIN="$BIN_DIR/beacon"
SERVICE_PIDFILE="$HOME_DIR/.beacon/endpoint/collector.pid"

mkdir -p "$BIN_DIR" "$HOME_DIR"

cat >"$COLLECTOR_BIN" <<'EOF'
#!/bin/sh
echo "fake beacon-otelcol for smoke test"
EOF
chmod +x "$COLLECTOR_BIN"

echo "Building temporary beacon-hooks..."
(
  cd "$ROOT_DIR/cli/beacon-hooks"
  go build -o "$HOOKS_BIN" .
)

echo "Building temporary beacon..."
(
  cd "$ROOT_DIR/cli/beacon"
  go build -o "$BEACON_BIN" .
)

# stdin comes from /dev/null so this behaves the same whether a developer runs it from a terminal
# or CI runs it headless. `endpoint install --user` is the one command here that would otherwise
# prompt for onboarding on a tty and hang the smoke test.
#
# XDG_CONFIG_HOME is pinned to the temporary HOME because OpenCode, Cursor and several other
# harnesses root their config at $XDG_CONFIG_HOME when it is set -- and CI runners set it, which
# would put the OpenCode plugin in the runner's real home instead of this test's.
run_beacon() {
  HOME="$HOME_DIR" XDG_CONFIG_HOME="$HOME_DIR/.config" "$BEACON_BIN" "$@" </dev/null
}

echo "Installing endpoint config in temporary HOME..."
INSTALL_OUTPUT="$TMP_DIR/install-output.txt"
run_beacon endpoint install \
  --user \
  --no-start \
  --service none \
  --collector "$COLLECTOR_BIN" \
  --log-path "$LOG_PATH" \
  --harness claude,codex \
  --otlp-grpc-port 55317 \
  --otlp-http-port 55318 >"$INSTALL_OUTPUT" 2>&1
cat "$INSTALL_OUTPUT"

if [ ! -f "$HOME_DIR/.beacon/endpoint/config.json" ]; then
  echo "install must write the endpoint config to the temporary HOME" >&2
  exit 1
fi
if [ ! -f "$HOME_DIR/.beacon/endpoint/otelcol.yaml" ]; then
  echo "install must write the collector config to the temporary HOME" >&2
  exit 1
fi
if [ ! -f "$LOG_PATH" ]; then
  echo "install must create the runtime log at the path it was given" >&2
  exit 1
fi

# install reports the service definition it wrote. Take that path rather than re-deriving it, so
# the assertion is about what the CLI actually did, and assert it exists before asserting that
# uninstall removes it.
SERVICE_DEFINITION="$(sed -n 's/^Service definition written to //p' "$INSTALL_OUTPUT" | tail -n 1)"
if [ -z "$SERVICE_DEFINITION" ]; then
  echo "install must report the service definition it wrote" >&2
  cat "$INSTALL_OUTPUT" >&2
  exit 1
fi
if [ ! -f "$SERVICE_DEFINITION" ]; then
  echo "install reported a service definition that is not on disk: $SERVICE_DEFINITION" >&2
  exit 1
fi
if [ "$SERVICE_DEFINITION" != "$SERVICE_PIDFILE" ]; then
  echo "--service none must write the supervised pidfile, got: $SERVICE_DEFINITION" >&2
  exit 1
fi

# A non-interactive install must never ask for an email or record an onboarding answer. Package
# postinstall scripts, MDM deployments, and CI all reach `endpoint install` without a terminal, so
# a prompt here is a broken fleet rollout.
# -E because the prompt strings are matched as alternates, and the second branch is the current
# email prompt ("Email › "), not the old "Email:".
if grep -qiE 'How are you using Beacon|Email .|free and open source' "$INSTALL_OUTPUT"; then
  echo "non-interactive endpoint install must not prompt for onboarding" >&2
  cat "$INSTALL_OUTPUT" >&2
  exit 1
fi
if [ -e "$HOME_DIR/.beacon/profile.json" ]; then
  echo "non-interactive endpoint install must not write an onboarding profile" >&2
  exit 1
fi

echo "Checking endpoint status..."
STATUS_OUTPUT="$TMP_DIR/status.txt"
run_beacon endpoint status --user --log-path "$LOG_PATH" >"$STATUS_OUTPUT"
if ! grep -q '^Inventory heartbeat: scheduled every' "$STATUS_OUTPUT"; then
  echo "endpoint status must report the scheduled inventory job" >&2
  cat "$STATUS_OUTPUT" >&2
  exit 1
fi

echo "Writing Wazuh validation event..."
run_beacon endpoint wazuh validate --user --log-path "$LOG_PATH" >/dev/null

echo "Checking Elastic Filebeat config generation..."
run_beacon endpoint elastic print-config --user --log-path "$LOG_PATH" >/dev/null

if ! grep -q '"action":"telemetry.enabled"' "$LOG_PATH"; then
  echo "expected telemetry.enabled event in runtime log" >&2
  exit 1
fi

if ! grep -q '"category":"validation"' "$LOG_PATH"; then
  echo "expected validation event in runtime log" >&2
  exit 1
fi

echo "Installing Cursor hooks in temporary HOME..."
run_beacon endpoint hooks install --harness cursor --user --log-path "$LOG_PATH" >/dev/null
run_beacon endpoint hooks status --harness cursor --user --log-path "$LOG_PATH" >/dev/null
if [ ! -f "$HOME_DIR/.cursor/hooks.json" ]; then
  echo "Cursor hooks install must write hooks.json under the temporary HOME" >&2
  exit 1
fi

# The installed command passes its settings as flags rather than as an inline BEACON_ENDPOINT_MODE=1
# prefix, so that prefix is no longer what identifies a Beacon hook. Asserting the log flag and the
# platform instead: the flag is what makes it an endpoint hook, and the platform is what scopes it
# to this runtime.
if ! grep -q -- "--log " "$HOME_DIR/.cursor/hooks.json"; then
  echo "expected Beacon hook command with --log in Cursor hooks.json" >&2
  exit 1
fi

if ! grep -q -- "--platform cursor" "$HOME_DIR/.cursor/hooks.json"; then
  echo "expected Beacon hook command scoped to cursor in Cursor hooks.json" >&2
  exit 1
fi

echo "Installing and exercising OpenCode plugin in temporary HOME..."
run_beacon endpoint hooks install --harness opencode --user --log-path "$LOG_PATH" >/dev/null
run_beacon endpoint hooks status --harness opencode --user --log-path "$LOG_PATH" >/dev/null
OPENCODE_PLUGIN="$HOME_DIR/.config/opencode/plugins/beacon.ts"
OPENCODE_HOOK="$HOME_DIR/.beacon/endpoint/hooks/beacon-hooks"
if [ ! -f "$OPENCODE_PLUGIN" ]; then
  echo "OpenCode plugin install must write $OPENCODE_PLUGIN" >&2
  exit 1
fi
if [ ! -x "$OPENCODE_HOOK" ]; then
  echo "OpenCode plugin install must leave an executable hook at $OPENCODE_HOOK" >&2
  exit 1
fi

if grep -q '__BEACON_' "$OPENCODE_PLUGIN"; then
  echo "OpenCode plugin contains unresolved Beacon placeholders" >&2
  exit 1
fi

emit_opencode() {
  printf '%s\n' "$1" | \
    HOME="$HOME_DIR" XDG_CONFIG_HOME="$HOME_DIR/.config" \
    BEACON_ENDPOINT_MODE=1 BEACON_ENDPOINT_LOG="$LOG_PATH" \
    "$OPENCODE_HOOK" --platform opencode opencode-event >/dev/null
}

emit_opencode '{"type":"chat.message","session_id":"ses_smoke","directory":"/tmp/project","model":"test/model","output":{"parts":[{"type":"text","text":"summarize"}]}}'
emit_opencode '{"type":"tool.execute.after","session_id":"ses_smoke","directory":"/tmp/project","tool_name":"bash","call_id":"call_bash","duration_ms":5,"tool_input":{"command":"git status --short"},"tool_response":{"output":"","metadata":{"exitCode":0}}}'
emit_opencode '{"type":"tool.execute.after","session_id":"ses_smoke","directory":"/tmp/project","tool_name":"write","call_id":"call_write","tool_input":{"filePath":"/tmp/project/smoke.txt","content":"value"},"tool_response":{"output":"ok","metadata":{}}}'
emit_opencode '{"type":"permission.replied","session_id":"ses_smoke","properties":{"sessionID":"ses_smoke","requestID":"per_smoke","reply":"reject"}}'
emit_opencode '{"type":"session.diff","session_id":"ses_smoke","properties":{"sessionID":"ses_smoke","diff":[]}}'

for action in prompt.submitted command.executed file.modified approval.denied; do
  if ! grep -q "\"action\":\"$action\"" "$LOG_PATH"; then
    echo "expected OpenCode $action event in runtime log" >&2
    exit 1
  fi
done

if grep '"session":{"id":"ses_smoke"' "$LOG_PATH" | grep -q 'opencode session diff observed'; then
  echo "empty OpenCode session diff produced a file event" >&2
  exit 1
fi

run_beacon endpoint hooks uninstall --harness opencode --user --log-path "$LOG_PATH" >/dev/null
if [ -e "$OPENCODE_PLUGIN" ]; then
  echo "OpenCode plugin uninstall must remove $OPENCODE_PLUGIN" >&2
  exit 1
fi

echo "Uninstalling endpoint config..."
run_beacon endpoint uninstall --user --log-path "$LOG_PATH" --keep-logs >/dev/null

if [ -f "$HOME_DIR/.beacon/endpoint/config.json" ]; then
  echo "endpoint config was not removed by uninstall" >&2
  exit 1
fi

# A service definition left behind is how a collector comes back at the next login after the
# operator was told it was removed -- the failure this assertion exists for, and the one that
# shipped once on Windows. This is the macOS script's "launchd plist survived uninstall".
if [ -f "$SERVICE_DEFINITION" ]; then
  echo "service definition survived uninstall: $SERVICE_DEFINITION" >&2
  exit 1
fi
echo "ok: the service definition install wrote was removed"

if [ ! -f "$LOG_PATH" ]; then
  echo "--keep-logs must preserve the runtime log through uninstall" >&2
  exit 1
fi

echo "SKIP: --service none has no scheduler, so the scheduled inventory job assertions did not run:"
echo "SKIP:   job written with --scheduled and this install's log path, and removed by uninstall."
echo "SKIP:   sh packaging/linux/smoke-systemd.sh covers the real systemd unit lifecycle."

echo "Linux endpoint smoke test passed."
