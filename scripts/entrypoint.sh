#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# berget-code-runner — Run a headless OpenCode session backed by
# Berget AI (sovereign-cloud, OpenAI-compatible) against a git repo.
# ============================================================

# --- 0. Fix volume ownership (runs as root, then drops to node) ---
if [ "$(id -u)" = "0" ]; then
  chown -R node:node /usercontent
  exec runuser -u node -- "$0" "$@"
fi

# Never let git prompt: a prompt echoes the remote URL.
export GIT_TERMINAL_PROMPT=0

# Masks credentials in anything printed (see redact.js). RUNNER_MASK_EXTRA holds
# values that are no longer in the environment; it is not exported.
RUNNER_MASK_EXTRA=""
mask() { RUNNER_MASK_EXTRA="${RUNNER_MASK_EXTRA}" node /runner/redact.js "$@"; }
add_mask() { RUNNER_MASK_EXTRA="${RUNNER_MASK_EXTRA}${1}"$'\n'; }
# decodes valid %XX only; a lone % or a backslash stays as it is
urldecode() { printf '%b' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g')"; }

echo "=== berget-code-runner ==="
echo "Starting at $(date -u '+%Y-%m-%dT%H:%M:%SZ')"

# --- 1. Validate required environment variables ---
if [ -z "${BERGET_API_KEY:-}" ]; then
  echo "ERROR: BERGET_API_KEY must be set (Berget AI API key)" >&2
  exit 1
fi

SOURCE_URL="${SOURCE_URL:-${GITHUB_URL:-}}"
if [ -z "${SOURCE_URL}" ]; then
  echo "ERROR: SOURCE_URL (or GITHUB_URL) is required — the git repository to clone" >&2
  exit 1
fi

PROMPT="${PROMPT:?PROMPT env var is required — the task for the agent to perform}"

MODEL="${MODEL:-}"
# OpenCode addresses models as <provider>/<model>. A Berget model id such as
# "google/gemma-4-31B-it" has a slash of its own, so it must always be given
# as "berget/<id>"; an id that already carries the prefix is accepted as is.
MODEL_ID="${MODEL#berget/}"
export MODEL_ID
MAX_TURNS="${MAX_TURNS:-}"
ALLOWEDTOOLS="${ALLOWEDTOOLS:-}"
DISALLOWEDTOOLS="${DISALLOWEDTOOLS:-}"
SUB_PATH="${SUB_PATH:-}"
BERGET_BASE_URL="${BERGET_BASE_URL:-https://api.berget.ai/v1}"

# Credentials in an http(s) SOURCE_URL: mask them before anything is printed.
URL_USERINFO=""
URL_HAS_PASS=0
URL_USER=""
URL_PASS=""
if [[ "${SOURCE_URL}" =~ ^([Hh][Tt][Tt][Pp][Ss]?)://([^/?#]*)@([^/?#]*) ]]; then
  URL_SCHEME=$(printf '%s' "${BASH_REMATCH[1]}" | tr 'A-Z' 'a-z')
  URL_USERINFO="${BASH_REMATCH[2]}"
  URL_HOST="${BASH_REMATCH[3]}"
  _user="${URL_USERINFO%%:*}"
  _pass=""
  if [[ "${URL_USERINFO}" == *:* ]]; then
    URL_HAS_PASS=1
    _pass="${URL_USERINFO#*:}"
  fi
  URL_USER=$(urldecode "${_user}")
  URL_PASS=$(urldecode "${_pass}")
  if [ -n "${_pass}" ] && [ "${_pass}" != "x-oauth-basic" ]; then
    add_mask "${_pass}"
    add_mask "${URL_PASS}"
  elif [ "${URL_HAS_PASS}" = "1" ] || [ "${#_user}" -ge 16 ] || [[ "${_user}" =~ ^(gh[pousr]_|github_pat_) ]]; then
    # the user part is the token; a short plain user name is left readable
    add_mask "${_user}"
    add_mask "${URL_USER}"
  fi
  unset _user _pass
fi
# A password with an unencoded / ? or # is not a valid URL, but must not be
# printed either. Digits after the colon read as a port, unless the name before
# it has no dot.
if [ -z "${URL_USERINFO}" ] && { [[ "${SOURCE_URL}" =~ ^[Hh][Tt][Tt][Pp][Ss]?://[^/?#]*:[^/?#]*[^0-9/?#][^/?#]*[/?#].*@ ]] \
  || [[ "${SOURCE_URL}" =~ ^[Hh][Tt][Tt][Pp][Ss]?://[^/?#.:]*:[0-9]*[/?#].*@ ]]; }; then
  _secret="${SOURCE_URL#*://}"
  _secret="${_secret#*:}"
  _secret="${_secret%@*}"
  add_mask "${_secret}"
  add_mask "${_secret%%#*}"
  add_mask "${_secret##*#}"
  unset _secret
fi

{
  echo "Source:      ${SOURCE_URL}"
  echo "Model:       ${MODEL_ID:-<default: google/gemma-4-31B-it>}"
  echo "Max turns:   ${MAX_TURNS:-<unlimited>}"
  echo "Sub path:    ${SUB_PATH:-<root>}"
  echo "Berget URL:  ${BERGET_BASE_URL}"
  echo "===================="
} | mask

# --- 2. Clone the repository ---
WORK_DIR="/usercontent"

BRANCH="${GIT_BRANCH:-}"
if [[ "${SOURCE_URL}" == *"#"* ]]; then
  BRANCH="${SOURCE_URL##*#}"
  SOURCE_URL="${SOURCE_URL%%#*}"
fi

export GIT_TOKEN="${GIT_TOKEN:-${GITHUB_TOKEN:-}}"
add_mask "${GIT_TOKEN}"

# Token file for GitHub-connection refresh (see token-refresh.sh). Lives on tmpfs when
# available. The credential helper prefers this file over GIT_TOKEN when it exists.
TOKEN_REFRESH_ENABLED=0
if [ -n "${GIT_TOKEN_REFRESH:-}" ] && [ -n "${DEPLOY_MANAGER_URL:-}" ]; then
  TOKEN_REFRESH_ENABLED=1
  if [ -d /dev/shm ] && [ -w /dev/shm ]; then
    TOKEN_DIR=$(mktemp -d /dev/shm/git-token.XXXXXX)
  else
    TOKEN_DIR=$(mktemp -d)
  fi
  chmod 700 "${TOKEN_DIR}"
  export GIT_TOKEN_FILE="${TOKEN_DIR}/token"
  # Seed with the token the run started with so gh sees it before the first refresh
  if [ -n "${GIT_TOKEN}" ]; then
    (umask 077; printf '%s' "${GIT_TOKEN}" > "${GIT_TOKEN_FILE}")
  fi
fi

# Set up git credential helper — never embed the token in the remote URL or git config.
# The helper script reads the refreshed token file (when present) or GIT_TOKEN from the
# environment at authentication time, so "git remote -v" and "git config --list" cannot
# leak the token.
if [ -n "${GIT_TOKEN}" ] || [ "${TOKEN_REFRESH_ENABLED}" = "1" ]; then
  GIT_CRED_HELPER=$(mktemp)
  cat > "${GIT_CRED_HELPER}" << 'CRED_EOF'
#!/bin/sh
if [ -n "${GIT_TOKEN_FILE:-}" ] && [ -s "${GIT_TOKEN_FILE}" ]; then
  _token=$(cat "${GIT_TOKEN_FILE}")
else
  _token="${GIT_TOKEN:-}"
fi
echo "username=x"
echo "password=${_token}"
CRED_EOF
  chmod +x "${GIT_CRED_HELPER}"
  git config --global credential.helper "${GIT_CRED_HELPER}"
  echo "Cloning private repository..."
else
  echo "Cloning public repository..."
fi

# Take the credentials out of SOURCE_URL and hand them to git for that host only.
# user:password wins over GIT_TOKEN; a bare token or user name yields to it.
if [ -n "${URL_USERINFO}" ]; then
  SOURCE_URL="${SOURCE_URL%%://*}://${SOURCE_URL#*://"${URL_USERINFO}"@}"
  if [ "${URL_HAS_PASS}" = "1" ] || { [ -z "${GIT_TOKEN}" ] && [ "${TOKEN_REFRESH_ENABLED:-0}" != "1" ]; }; then
    if [ "${URL_HAS_PASS}" = "1" ]; then
      export RUNNER_URL_USER="${URL_USER}" RUNNER_URL_PASS="${URL_PASS}"
    else
      export RUNNER_URL_USER="x" RUNNER_URL_PASS="${URL_USER}"
    fi
    export RUNNER_URL_SCHEME="${URL_SCHEME}"
    # as git names it to the helper: decoded, and without an empty port
    _host=$(urldecode "${URL_HOST%:}")
    export RUNNER_URL_HOST="$(printf '%s' "${_host}" | tr 'A-Z' 'a-z')"
    URL_CRED_HELPER=$(mktemp)
    # the helper checks the host itself: git's per-URL config does not match
    # every host name (one with "_" and a port, for instance)
    cat > "${URL_CRED_HELPER}" << 'URL_CRED_EOF'
#!/bin/sh
[ "$1" = "get" ] || exit 0
protocol=""
host=""
while IFS= read -r line && [ -n "${line}" ]; do
  case "${line}" in
    protocol=*) protocol=$(printf '%s' "${line#protocol=}" | tr 'A-Z' 'a-z') ;;
    host=*) host=$(printf '%s' "${line#host=}" | tr 'A-Z' 'a-z') ;;
  esac
done
[ "${protocol}" = "${RUNNER_URL_SCHEME}" ] && [ "${host}" = "${RUNNER_URL_HOST}" ] || exit 0
printf 'username=%s\n' "${RUNNER_URL_USER}"
printf 'password=%s\n' "${RUNNER_URL_PASS}"
URL_CRED_EOF
    chmod +x "${URL_CRED_HELPER}"
    # asked before the helper above, and silent for every other host
    git config --global --replace-all credential.helper "${URL_CRED_HELPER}"
    if [ -n "${GIT_CRED_HELPER:-}" ]; then
      git config --global --add credential.helper "${GIT_CRED_HELPER}"
    fi
  elif [ -z "${GIT_TOKEN}" ]; then
    # token refresh: start from the URL token, the refresher replaces it
    export GIT_TOKEN="${URL_USER}"
    (umask 077; printf '%s' "${GIT_TOKEN}" > "${GIT_TOKEN_FILE}")
  fi
fi

CLONE_ARGS=("--depth" "1")
if [ -n "${BRANCH}" ]; then
  CLONE_ARGS+=("--branch" "${BRANCH}")
  echo "Branch: ${BRANCH}" | mask
fi

git clone "${CLONE_ARGS[@]}" "${SOURCE_URL}" "${WORK_DIR}" 2>&1 | mask
echo "Repository cloned successfully."

if [ -n "${SUB_PATH}" ]; then
  WORK_DIR="${WORK_DIR}/${SUB_PATH}"
  if [ ! -d "${WORK_DIR}" ]; then
    echo "ERROR: SUB_PATH '${SUB_PATH}' does not exist in the repository" >&2
    exit 1
  fi
  echo "Using sub-path: ${SUB_PATH}"
fi

cd "${WORK_DIR}"
echo "Working directory: $(pwd)"

git config user.email "agent@berget.ai"
git config user.name "Berget Agent"
echo "Git identity set: Berget Agent <agent@berget.ai>"

if [ -f "AGENTS.md" ]; then echo "Found AGENTS.md in repository."; fi
if [ -f "CLAUDE.md" ]; then echo "Found CLAUDE.md in repository."; fi
if [ -d ".opencode" ]; then echo "Found .opencode/ directory in repository."; fi

# --- 3. Load environment variables from config service ---
if [ -n "${OSC_ACCESS_TOKEN:-}" ] && [ -n "${CONFIG_SVC:-}" ]; then
  if [ -z "${OSC_ENV:-}" ] && [ -n "${OSC_MCP_URL:-}" ]; then
    _extracted=$(echo "${OSC_MCP_URL}" | sed -n 's|.*\.svc\.\([a-z]*\)\.osaas\.io.*|\1|p')
    if [ -n "${_extracted}" ]; then OSC_ENV="${_extracted}"; else OSC_ENV="prod"; fi
  fi

  add_mask "${OSC_ACCESS_TOKEN}"

  REFRESH_RESULT=$(curl -sf -X POST \
    "https://token.svc.${OSC_ENV:-prod}.osaas.io/runner-token/refresh" \
    -H "Content-Type: application/json" \
    -d "{\"token\":\"${OSC_ACCESS_TOKEN}\"}" 2>/dev/null) || true
  if [ -n "${REFRESH_RESULT:-}" ]; then
    FRESH_PAT=$(echo "${REFRESH_RESULT}" | jq -r '.token // empty')
    if [ -n "${FRESH_PAT}" ]; then
      export OSC_ACCESS_TOKEN="${FRESH_PAT}"
      echo "[CONFIG] Refreshed access token via runner refresh token"
    fi
  fi

  echo "[CONFIG] Loading environment variables from config service '${CONFIG_SVC}'"
  config_env_output=$(npx -y @osaas/cli@latest web config-to-env --env "${OSC_ENV:-prod}" "${CONFIG_SVC}" 2>&1) || true
  config_exit=$?
  if [ ${config_exit} -eq 0 ]; then
    valid_exports=$(echo "${config_env_output}" | grep "^export [A-Za-z_][A-Za-z0-9_]*=" || true)
    if [ -n "${valid_exports}" ]; then
      # A value that breaks the quoting would be printed by the shell: discard
      # its output and say only that loading failed.
      exec 3>&1
      trap 'rc=$?; echo "[CONFIG] ERROR: could not load the exported variables" >&3; exit $((rc ? rc : 1))' EXIT
      { eval "${valid_exports}"; } >/dev/null 2>&1
      trap - EXIT
      exec 3>&-
      # names only: redact.js masks the values of the variables loaded here
      export RUNNER_CONFIG_VARS="$(echo "${valid_exports}" | sed -n 's/^export \([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' | tr '\n' ' ')"
      var_count=$(echo "${valid_exports}" | wc -l | tr -d ' ')
      echo "[CONFIG] Loaded ${var_count} environment variable(s)"
    else
      echo "[CONFIG] WARNING: Config service returned success but no valid export statements."
      echo "[CONFIG] Raw output: ${config_env_output}" | mask --config
    fi
  else
    echo "[CONFIG] ERROR: Failed to load config from '${CONFIG_SVC}' (exit code ${config_exit})."
    echo "[CONFIG] Raw output: ${config_env_output}" | mask --config
    if echo "${config_env_output}" | grep -qi "expired\|unauthorized\|401"; then
      echo "[CONFIG] Your OSC_ACCESS_TOKEN may have expired. Refresh it and retry."
    fi
  fi
fi

# Record whether GH_TOKEN came from the parameter store. The gh shim only uses the
# GitHub-connection token when this is not "paramstore" (a parameter-store GH_TOKEN
# always takes precedence).
if [ -n "${GH_TOKEN:-}" ]; then
  export GH_TOKEN_SOURCE=paramstore
fi

# Start the background token refresher (GitHub connection, runs longer than 1 h)
if [ "${TOKEN_REFRESH_ENABLED}" = "1" ]; then
  if [ -n "${TASK_ID:-}" ] && [ -n "${RUN_ID:-}" ] && [ -n "${TENANT_ID:-}" ]; then
    /runner/token-refresh.sh &
    echo "[GIT-TOKEN] Background token refresh started (every ${TOKEN_REFRESH_INTERVAL:-2700}s)"
  else
    echo "[GIT-TOKEN] WARNING: GIT_TOKEN_REFRESH set but TASK_ID, RUN_ID or TENANT_ID missing; token will not be refreshed"
  fi
fi

# --- 4. Configure GitHub CLI ---
if [ -n "${GIT_TOKEN}" ]; then
  # The global credential helper (set during clone above) handles subsequent
  # git operations — no url.insteadOf rewrite needed. That pattern embedded the
  # token in ~/.gitconfig, making it visible via "git config --list".
  : # no-op
fi
if [ -n "${GITHUB_TOKEN:-}" ]; then
  echo "${GITHUB_TOKEN}" | gh auth login --with-token 2>/dev/null && \
    echo "GitHub CLI authenticated." || \
    echo "GitHub CLI authentication skipped (token may not be a GitHub PAT)."
fi

# --- 5. Generate OpenCode provider config (Berget AI) ---
# NOTE: must run AFTER step 3 so a config-service-provided BERGET_API_KEY is honored.
. /runner/write-opencode-config.sh

# --- 6. Configure OSC MCP server (if token available) ---
if [ -n "${OSC_ACCESS_TOKEN:-}" ]; then
  echo "Configuring OSC MCP server for OpenCode..."
  CONFIG_FILE="${OPENCODE_CONFIG_DIR:-${HOME}/.config/opencode}/opencode.json"
  MCP_URL="${OSC_MCP_URL:-https://mcp.osaas.io/mcp}"
  # The token is referenced through OpenCode's {env:...} templating so the literal
  # secret is not written to disk (OSC_ACCESS_TOKEN is exported to the session below).
  export OSC_ACCESS_TOKEN
  tmp=$(mktemp)
  if ! jq --arg url "${MCP_URL}" --arg auth 'Bearer {env:OSC_ACCESS_TOKEN}' \
    '.mcp = ((.mcp // {}) + {
       "OSC": { "type": "remote", "url": $url, "enabled": true,
                "headers": { "Authorization": $auth } }
     })' "${CONFIG_FILE}" > "${tmp}"; then
    echo "ERROR: failed to add the OSC MCP server to ${CONFIG_FILE}" >&2
    exit 1
  fi
  mv "${tmp}" "${CONFIG_FILE}"
  # Verify the server is in the config — fail loudly instead of running without MCP.
  if [ "$(jq -r '.mcp.OSC.url // empty' "${CONFIG_FILE}")" != "${MCP_URL}" ]; then
    echo "ERROR: OSC MCP server registration did not stick in ${CONFIG_FILE}" >&2
    exit 1
  fi
  echo "OSC MCP server configured (${MCP_URL})" | mask
fi

# --- 7. Build the OpenCode command ---
OPENCODE_ARGS=("run" "--dangerously-skip-permissions")

if [ -n "${MODEL_ID}" ]; then
  OPENCODE_ARGS+=("--model" "berget/${MODEL_ID}")
fi

# Stream JSON events by default so tool calls, tool results and intermediate
# turns are visible; format-stream.js turns them into human-readable stdout.
# VERBOSE=0 falls back to plain output (OpenCode's default text format),
# RAW_JSON=1 emits the raw JSONL events without the formatter.
STREAM_JSON_ENABLED=0
if [ "${VERBOSE:-1}" != "0" ] && [ "${VERBOSE:-1}" != "false" ]; then
  OPENCODE_ARGS+=("--format" "json")
  STREAM_JSON_ENABLED=1
elif [ "${RAW_JSON:-0}" = "1" ] || [ "${RAW_JSON:-0}" = "true" ]; then
  OPENCODE_ARGS+=("--format" "json")
fi

if [ -n "${MAX_TURNS}" ]; then
  echo "[WARN] MAX_TURNS=${MAX_TURNS} provided but OpenCode 'run' has no turn-limit flag; ignoring."
fi

if [ -n "${ALLOWEDTOOLS}" ] || [ -n "${DISALLOWEDTOOLS}" ]; then
  echo "[WARN] ALLOWEDTOOLS/DISALLOWEDTOOLS use Claude Code tool names and are not applied by OpenCode; ignoring."
fi

# --- 8. Run the OpenCode session ---
echo ""
echo "=== OpenCode (Berget) session starting ==="
echo "Prompt: ${PROMPT}" | mask
echo "==========================================="
echo ""

export BERGET_API_KEY="${BERGET_API_KEY}"
export OPENCODE_DISABLE_AUTOUPDATE=1

if [ "${STREAM_JSON_ENABLED}" = "1" ] && [ "${RAW_JSON:-0}" != "1" ] && [ "${RAW_JSON:-0}" != "true" ]; then
  set +e
  RUNNER_MASK_EXTRA="${RUNNER_MASK_EXTRA}" node /runner/redact.js --run-stderr -- \
    opencode "${OPENCODE_ARGS[@]}" "${PROMPT}" | RUNNER_MASK_EXTRA="${RUNNER_MASK_EXTRA}" node /runner/format-stream.js
  EXIT_CODE=${PIPESTATUS[0]}
  set -e
else
  set +e
  mask --run -- opencode "${OPENCODE_ARGS[@]}" "${PROMPT}"
  EXIT_CODE=$?
  set -e
fi

echo ""
echo "=== OpenCode session ended ==="
echo "Exit code: ${EXIT_CODE}"
echo "Finished at $(date -u '+%Y-%m-%dT%H:%M:%SZ')"

exit ${EXIT_CODE}
