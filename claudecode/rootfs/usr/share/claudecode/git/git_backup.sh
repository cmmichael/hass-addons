#!/bin/sh
# Safety-net commit + push of the HA config directory, for changes made outside Claude
# sessions (UI edits, HACS updates, registry churn). Shipped by the Claude Code add-on:
# /usr/share/claudecode/git/git_backup.sh (see README.md next to it).
#
# Copy it to /homeassistant/shell/git_backup.sh and call it from Home Assistant:
#
#   shell_command:
#     git_backup: 'sh /config/shell/git_backup.sh'
#
# It runs INSIDE the HA Core container (which has git), so the path is /config there,
# not /homeassistant. Push auth comes from the repository's own config (a credential in
# the remote URL or a repo-local credential helper) — nothing in the HA Core container's
# home directory survives an HA update.
#
# A failed add or commit (a stale .git/index.lock, no identity, "dubious ownership") exits
# non-zero with git's message, so the shell_command fails visibly instead of pushing
# nothing and reporting success.
cd "${HA_CONFIG_DIR:-/config}" || exit 1

out=$(git add -A 2>&1) || { echo "git_backup: git add failed: $out"; exit 1; }

# Lightweight staged-path guard (the add-on's pre-commit hook does not exist
# inside the HA Core container): inspect only newly added/copied/modified/renamed
# staged paths so unchanged tracked files do not stall backups, unstage any match
# cleanly, and still commit/push the remaining clean changes.
secret_hits=$(git -c core.quotePath=false diff --cached --name-only --diff-filter=ACMR | grep -E \
  -e '(^|/)secrets?\.ya?ml$' \
  -e '(^|/)claudecode_jobs\.yaml$' \
  -e '^claude-login-url\.txt$' \
  -e '^\.storage/(auth|auth_provider\..*|auth_module\..*|core\.config_entries|application_credentials|cloud|mobile_app|onboarding|backup)$' \
  -e '^\.claudecode/(\.credentials\.json.*|\.claude\.json.*|gh/.*|jobs/_notify\.yaml)$' \
  -e '\.(pem|key|p12|pfx|kdbx|token)$' || true)
if [ -n "$secret_hits" ]; then
  printf '%s\n' "$secret_hits" | while IFS= read -r p; do
    [ -n "$p" ] && git reset -q -- ":(literal)$p"
  done
  echo "git_backup: skipped and unstaged credential files (not committed):"
  printf '%s\n' "$secret_hits" | sed 's/^/  /'
fi

if ! git diff --cached --quiet; then
  out=$(git commit -m "Auto-backup: $(date '+%Y-%m-%d %H:%M')" 2>&1) \
    || { echo "git_backup: git commit failed: $out"; exit 1; }
fi

# Push even when nothing was committed: a no-op push is cheap and also delivers earlier
# commits whose push failed (network down). Redact any embedded user:token@ in URLs while
# preserving git push's exit status.
push_out=$(git push origin HEAD 2>&1)
push_rc=$?
if [ -n "$push_out" ]; then
  printf '%s\n' "$push_out" | sed -E 's#(https?://)[^/@[:space:]]+@#\1[REDACTED]@#g'
fi
[ "$push_rc" -ne 0 ] && exit "$push_rc"
[ -n "$secret_hits" ] && exit 1
exit 0
