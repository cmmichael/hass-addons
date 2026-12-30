#!/bin/bash
# Headless Claude Code runs triggered from Home Assistant automations.
#
# An automation calls the built-in hassio.addon_stdin service with a JSON
# payload, one object per line:
#
#   {"prompt": "...", "model": "sonnet", "run_id": "my-task"}
#   {"prompt_file": "/share/task.md", "allowed_tools": ["mcp__homeassistant__*"]}
#   {"abort": true}
#
# Task fields (one of prompt/prompt_file required): prompt, prompt_file,
# model, allowed_tools, run_id.
# Control messages: {"abort": true} hard-kills the currently running task.
#
# One task runs at a time; a task arriving while one is active is rejected
# with a claudecode_run_rejected event. Outcomes are reported as HA events
# claudecode_run_started / claudecode_run_finished (the latter carries
# aborted: true when the run was killed by an abort message).

ORIG_UMASK=$(umask)
umask 077

# Paths and the Supervisor address can be overridden for tests; the defaults are the add-on's.
OPTS=${STDIN_RUNNER_OPTIONS:-/data/options.json}
SUPERVISOR_URL=${STDIN_RUNNER_SUPERVISOR_URL:-http://supervisor}
PROMPT_FILE_ROOTS=${STDIN_RUNNER_PROMPT_ROOTS:-/share:/config:/homeassistant}
DEFAULT_MODEL=$(jq -r '.default_task_model // ""' "$OPTS")
DEFAULT_TOOLS=$(jq -c '.default_task_allowed_tools // []' "$OPTS")
MAX_MINUTES=$(jq -r '.task_max_runtime_minutes // 30' "$OPTS")
[[ "$MAX_MINUTES" =~ ^[0-9]+$ ]] && [ "$MAX_MINUTES" -ge 1 ] || MAX_MINUTES=30

LOG_DIR=${STDIN_RUNNER_LOG_DIR:-/config/task-logs}
mkdir -p "$LOG_DIR" 2>/dev/null || LOG_DIR=/homeassistant/.claudecode/task-logs
mkdir -p "$LOG_DIR"
chmod 700 "$LOG_DIR" 2>/dev/null || true

RUN_DIR=${STDIN_RUNNER_RUN_DIR:-/tmp/claudecode-task}
mkdir -p "$RUN_DIR"
chmod 700 "$RUN_DIR" 2>/dev/null || true

fire_event() {
    local event="$1" payload="$2"
    printf 'Authorization: Bearer %s\n' "${SUPERVISOR_TOKEN}" \
        | curl -s -m 10 -X POST \
            -H @- \
            -H "Content-Type: application/json" \
            -d "$payload" \
            "${SUPERVISOR_URL}/core/api/events/${event}" > /dev/null
}

resolve_prompt_file() {
    local raw="$1" resolved root rroot
    resolved=$(realpath -e -- "$raw" 2>/dev/null) || return 1
    [ -f "$resolved" ] || return 1
    # Reject known sensitive credential/config paths even inside approved roots.
    case "$resolved" in
        */.storage/*|*/.claudecode/*|*/.ssh/*|*/.cloud/*) return 1 ;;
        */secrets.yaml|*/secrets.yml|*/secret.yaml|*/secret.yml) return 1 ;;
        */claudecode_jobs.yaml|*/claude-login-url.txt|*/coordinator_backup.json) return 1 ;;
        */.env|*/.env.*|*.env|*.key|*.pem|*.p12|*.pfx|*.jks|*.ppk|*.kdbx|*.token) return 1 ;;
        */id_rsa*|*/id_ed25519*|*/id_ecdsa*|*/id_dsa*) return 1 ;;
    esac
    local IFS=':'
    for root in $PROMPT_FILE_ROOTS; do
        [ -n "$root" ] || continue
        rroot=$(realpath -e -- "$root" 2>/dev/null) || continue
        case "$resolved" in
            "$rroot"/*) printf '%s\n' "$resolved"; return 0 ;;
        esac
    done
    return 1
}

redact_tail() {
    local text="$1"
    [ -n "${SUPERVISOR_TOKEN:-}" ] && text=${text//"$SUPERVISOR_TOKEN"/[REDACTED]}
    [ -n "${HA_TOKEN:-}" ] && text=${text//"$HA_TOKEN"/[REDACTED]}
    printf '%s' "$text"
}

run_active() {
    [ -n "$WATCHER_PID" ] && kill -0 "$WATCHER_PID" 2>/dev/null
}

WATCHER_PID=""

echo "[INFO] stdin task runner ready (default model: ${DEFAULT_MODEL:-claude default}, max ${MAX_MINUTES} min)"
fire_event claudecode_runner_ready "$(jq -n --arg m "${DEFAULT_MODEL:-default}" '{model: $m}')"

while IFS= read -r line; do
    [ -z "$line" ] && continue
    if ! jq -e 'type == "object"' > /dev/null 2>&1 <<< "$line"; then
        echo "[WARN] task runner: ignoring non-object JSON stdin line"
        continue
    fi

    # ---- control: abort --------------------------------------------------
    if [ "$(jq -r '.abort // false' <<< "$line")" = "true" ]; then
        if run_active; then
            echo "[INFO] task runner: aborting current run"
            touch "$RUN_DIR/aborted"
            PGID=$(cat "$RUN_DIR/pgid" 2>/dev/null)
            if [[ "$PGID" =~ ^[0-9]+$ ]] && [ "$PGID" -gt 1 ]; then
                kill -TERM -- "-$PGID" 2>/dev/null
                sleep 2
                kill -KILL -- "-$PGID" 2>/dev/null
            fi
        else
            echo "[INFO] task runner: abort received but no run is active"
        fi
        continue
    fi

    # ---- task ------------------------------------------------------------
    RUN_ID=$(jq -r '.run_id // "task"' <<< "$line")
    # The id names the log file, so keep it to one bounded path component: anything
    # else becomes "_", and an empty or dot-only id falls back to "task".
    RUN_ID=$(printf '%s' "$RUN_ID" | tr -c 'A-Za-z0-9_.-' '_')
    case "$RUN_ID" in ""|.|..|.*) RUN_ID="task${RUN_ID}" ;; esac
    RUN_ID=${RUN_ID:0:120}
    if run_active; then
        echo "[WARN] task runner: busy - rejecting '$RUN_ID'"
        fire_event claudecode_run_rejected \
            "$(jq -n --arg id "$RUN_ID" '{run_id: $id, reason: "another run is active"}')"
        continue
    fi

    MODEL=$(jq -r '.model // empty' <<< "$line")
    [ -z "$MODEL" ] && MODEL="$DEFAULT_MODEL"
    TOOLS=$(jq -c 'if (.allowed_tools // []) | length > 0 then .allowed_tools else empty end' <<< "$line")
    [ -z "$TOOLS" ] && TOOLS="$DEFAULT_TOOLS"
    PROMPT=$(jq -r '.prompt // empty' <<< "$line")
    PROMPT_FILE=$(jq -r '.prompt_file // empty' <<< "$line")
    if [ -z "$PROMPT" ] && [ -n "$PROMPT_FILE" ]; then
        if RESOLVED_PROMPT_FILE=$(resolve_prompt_file "$PROMPT_FILE"); then
            PROMPT=$(cat "$RESOLVED_PROMPT_FILE")
        else
            echo "[WARN] task runner: run '$RUN_ID' prompt_file rejected (outside allowed roots or sensitive path)"
            fire_event claudecode_run_finished \
                "$(jq -n --arg id "$RUN_ID" '{run_id: $id, success: false, error: "prompt_file not allowed"}')"
            continue
        fi
    fi
    if [ -z "$PROMPT" ]; then
        echo "[WARN] task runner: run '$RUN_ID' has no prompt/prompt_file - skipped"
        fire_event claudecode_run_finished \
            "$(jq -n --arg id "$RUN_ID" '{run_id: $id, success: false, error: "no prompt provided"}')"
        continue
    fi

    TS=$(date +%Y%m%d-%H%M%S)
    LOG_FILE="${LOG_DIR}/${RUN_ID}-${TS}.log"
    rm -f "$RUN_DIR/aborted" "$RUN_DIR/pgid"
    printf '%s' "$PROMPT" > "$RUN_DIR/prompt"
    echo "$MODEL" > "$RUN_DIR/model"
    echo "$TOOLS" > "$RUN_DIR/tools"

    echo "[INFO] task runner: starting '$RUN_ID' (model: ${MODEL:-default}, log: $LOG_FILE)"
    fire_event claudecode_run_started \
        "$(jq -n --arg id "$RUN_ID" --arg log "$LOG_FILE" '{run_id: $id, log_path: $log}')"

    (
        START=$(date +%s)
        # dontAsk: a headless run cannot answer a permission prompt, so only the
        # allow-list (task, option, or settings.json) grants a tool; the terminal
        # default permission mode (auto, bypassPermissions) must not leak in.
        # timeout -k: a claude that ignores TERM is killed 30s later, or the
        # runner would stay busy forever.
        # Prompt is fed via stdin so it stays out of /proc/<pid>/cmdline and
        # cannot be parsed as a CLI option even if it starts with '-'.
        MAX_SECS=$((MAX_MINUTES * 60))
        setsid bash -c '
            run_dir="$1"
            max_secs="$2"
            orig_umask="$3"
            echo $$ > "$run_dir/pgid"
            ARGS=()
            MODEL=$(cat "$run_dir/model")
            [ -n "$MODEL" ] && ARGS+=(--model "$MODEL")
            while IFS= read -r tool; do
                ARGS+=(--allowedTools "$tool")
            done < <(jq -r ".[]" "$run_dir/tools")
            umask "$orig_umask"
            exec timeout -k 30 "$max_secs" claude --permission-mode dontAsk -p "${ARGS[@]}" < "$run_dir/prompt"
        ' _ "$RUN_DIR" "$MAX_SECS" "$ORIG_UMASK" > "$LOG_FILE" 2>&1
        CODE=$?
        DURATION=$(( $(date +%s) - START ))
        ABORTED=false
        [ -f "$RUN_DIR/aborted" ] && ABORTED=true && rm -f "$RUN_DIR/aborted"
        SUCCESS=false
        [ "$CODE" -eq 0 ] && [ "$ABORTED" = "false" ] && SUCCESS=true
        TAIL=$(redact_tail "$(tail -c 2048 "$LOG_FILE" 2>/dev/null)" | tail -c 400)
        echo "[INFO] task runner: '$RUN_ID' finished (exit $CODE, aborted=$ABORTED, ${DURATION}s)"
        fire_event claudecode_run_finished \
            "$(jq -n --arg id "$RUN_ID" --arg log "$LOG_FILE" \
                  --argjson ok "$SUCCESS" --argjson code "$CODE" \
                  --argjson dur "$DURATION" --argjson ab "$ABORTED" \
                  --arg tail "$TAIL" \
                  '{run_id: $id, success: $ok, exit_code: $code, duration_seconds: $dur, aborted: $ab, log_path: $log, output_tail: $tail}')"
    ) &
    WATCHER_PID=$!
done
echo "[INFO] task runner: stdin closed, exiting"
