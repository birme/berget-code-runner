#!/usr/bin/env bash
# No credential may appear in the runner's own output. Runs the real entrypoint
# with fake credentials and stubbed tools, and clones from a local git server
# with real git. All credentials here are made up.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP=$(mktemp -d) || exit 1
FAILS=0
PASSES=0
trap '[ -n "${SRV_PID:-}" ] && kill "${SRV_PID}" 2>/dev/null; rm -rf "${TMP:?}"' EXIT

ok()   { PASSES=$((PASSES+1)); echo "ok   - $1"; }
fail() { FAILS=$((FAILS+1)); echo "FAIL - $1"; }
check() { if eval "$2"; then ok "$1"; else fail "$1"; fi; }
# every fake credential contains "FAKE"
clean() { ! grep -a "FAKE" "$1"; }

if [ "$(id -u)" = "0" ]; then echo "mask tests are skipped as root"; exit 0; fi

NODE_DIR="$(dirname "$(command -v node)")"
BASE_PATH="/usr/bin:/bin:${NODE_DIR}:$(dirname "$(command -v jq)")"
sed -e "s#/usercontent#${TMP}/uc#g" -e "s#/runner/#${ROOT}/scripts/#g" \
  "${ROOT}/scripts/entrypoint.sh" > "${TMP}/entrypoint.sh"

# --- stubs ---------------------------------------------------------------
mkdir -p "${TMP}/bin" "${TMP}/gitstub" "${TMP}/uc" "${TMP}/home"
cat > "${TMP}/gitstub/git" <<'STUB'
#!/bin/sh
[ "$1" = "clone" ] && echo "stub clone saw token ${GIT_TOKEN:-none}"
exit 0
STUB
cat > "${TMP}/bin/npx" <<'STUB'
#!/bin/sh
cat "${CONFIG_ANSWER}"
STUB
printf '#!/bin/sh\necho "{\\"token\\":\\"FAKEfreshToken55\\"}"\n' > "${TMP}/bin/curl"
cat > "${TMP}/bin/opencode" <<'STUB'
#!/bin/sh
case "$1" in
  --version) echo "0.0.0"; exit 0 ;;
  mcp) [ "$2" = "list" ] && echo "OSC: ok" || echo "added, header Authorization: Bearer ${OSC_ACCESS_TOKEN}"; exit 0 ;;
esac
leak="key=${BERGET_API_KEY} osc=${OSC_ACCESS_TOKEN} git=${GIT_TOKEN:-} db=${MY_DB_PASSWORD:-} old=${OSC_BEFORE:-} url=${RUNNER_URL_PASS:-}"
shapes='ghp_FAKEabcdefghij1234567890 https://u:FAKEpw@h.example x-pat-jwt: FAKEpatvalue eyJFAKEheader1.eyJFAKEbody22.FAKEsignature'
long=$(printf '%0480d' 0)
printf '{"type":"tool_use","part":{"tool":"bash","state":{"status":"completed","input":{"command":"echo %s"},"output":"%s %s"}}}\n' "${leak}" "${leak}" "${shapes}"
printf '{"type":"tool_use","part":{"tool":"bash","state":{"status":"completed","input":{},"output":"%s %s"}}}\n' "${long}" "${BERGET_API_KEY}"
printf '%s\n' "stderr ${leak} ${shapes}" >&2
echo "a line without credentials: https://github.com/acme/a.git exit=ok"
exit "${AGENT_EXIT:-0}"
STUB
chmod +x "${TMP}/bin/"* "${TMP}/gitstub/git"

run_entry() { # args: PATH prefix, then env assignments; output in ${TMP}/out
  local prefix="$1"; shift
  env -i PATH="${prefix}${TMP}/bin:${BASE_PATH}" HOME="${TMP}/home" GIT_CONFIG_NOSYSTEM=1 \
    CONFIG_ANSWER="${TMP}/answer" PROMPT="use token ghp_FAKEprompt1234567890abcd please" \
    BERGET_API_KEY=FAKEmodelKey22222 "$@" \
    bash "${TMP}/entrypoint.sh" > "${TMP}/out" 2>&1
  RC=$?
}

FULL=(SOURCE_URL="https://FAKEurlCred11111@git.example.invalid/acme/a.git"
  OSC_ACCESS_TOKEN=FAKEoscToken33333 CONFIG_SVC=cfg
  OSC_BEFORE=FAKEoscToken33333)
printf "export MY_DB_PASSWORD='FAKEconfigValue444'\nexport SHORT='1'\n" > "${TMP}/answer"

for mode in "VERBOSE=1" "VERBOSE=0" "RAW_JSON=1"; do
  run_entry "${TMP}/gitstub:" "${FULL[@]}" "${mode}" AGENT_EXIT=7
  check "${mode}: no credential in the output" 'clean "${TMP}/out"'
  check "${mode}: agent output is still printed" 'grep -q "stderr key=\[REDACTED\]" "${TMP}/out"'
  check "${mode}: a line without credentials is unchanged" 'grep -qx "a line without credentials: https://github.com/acme/a.git exit=ok" "${TMP}/out"'
  check "${mode}: the agent exit code is kept" '[ ${RC} -eq 7 ]'
done
run_entry "${TMP}/gitstub:" "${FULL[@]}"
check "exit code 0 is kept" '[ ${RC} -eq 0 ]'
check "Source line keeps the host" 'grep -q "^Source: .*\[REDACTED\]@git.example.invalid/acme/a.git$" "${TMP}/out"'

# config answers that are printed raw
printf "export my-key='FAKEinvalidName555\nFAKEsecondLine666'\n{\"apiKey\": \"FAKEjsonValue777\"}\nError: rejected token=FAKEerrorValue888 for FAKEoscToken33333\n" > "${TMP}/answer"
run_entry "${TMP}/gitstub:" "${FULL[@]}"
check "raw config answer: no credential in the output" 'clean "${TMP}/out"'
check "raw config answer: it is still printed, line by line" 'grep -q "Raw output: export my-key=\[REDACTED\]" "${TMP}/out" && grep -q "Error: rejected token=\[REDACTED\]" "${TMP}/out"'

# --- URL forms --------------------------------------------------------------
printf "export A='1'\n" > "${TMP}/answer"
for userinfo in 'FAKEtokenOnly1234:' 'u:FAKEab cdFAKEef' "u:FAKEab'cdFAKEef" 'u:FAKEpa@ssFAKEword' \
  'u:FAKEab/cdFAKEef' 'u:FAKEab#cdFAKEef' 'u:FAKEab?cdFAKEef' 'u:/FAKEabcdef' 'u:123/FAKEabcdef' 'u:12#FAKEabcdef'; do
  run_entry "${TMP}/gitstub:" SOURCE_URL="https://${userinfo}@git.example.invalid/a.git"
  check "no credential printed for userinfo '${userinfo}'" 'clean <(grep -E "^(Source|Branch|stub)" "${TMP}/out")'
done
run_entry "${TMP}/gitstub:" SOURCE_URL="https://birme@git.example.invalid/a.git" GIT_TOKEN=FAKEgitToken4444
check "a plain user name in SOURCE_URL is not masked elsewhere" 'grep -qx "a line without credentials: https://github.com/acme/a.git exit=ok" "${TMP}/out" && ! grep -q "git=.*birme" "${TMP}/out"'
run_entry "${TMP}/gitstub:" SOURCE_URL="https://u:FAKEpassword@git.example.invalid/a.git#feature@v2"
check "a branch with @ stays readable" 'grep -qx "Source:      https://\[REDACTED\]@git.example.invalid/a.git#feature@v2" "${TMP}/out" && grep -qx "Branch: feature@v2" "${TMP}/out"'

# --- shapes of values the runner does not know ------------------------------
while IFS= read -r line; do
  printf '%s\n' "${line}" | env -i PATH="${BASE_PATH}" node "${ROOT}/scripts/redact.js" > "${TMP}/out"
  check "masked: ${line//FAKE/F-}" 'clean "${TMP}/out"'
done <<'CASES'
{"c":"a\nghp_FAKEabcdefghij1234567890"}
{"c":"a\nAuthorization: Bearer FAKEopaque123456"}
{"c":"a\neyJFAKEheader1.eyJFAKEbody22.FAKEsignature"}
access_token_eyJFAKEheader1.eyJFAKEbody22.FAKEsignature
map[Authorization:[Bearer FAKEsk-abc123456789]]
Authorization: (Bearer FAKEsk-abc123456789)
https://user:FAKEpa@ssFAKEword@git.example/a.git
https://FAKEtoken:@git.example/a.git
CASES
printf '\033[32mghp_FAKEabcdefghij1234567890\033[0m \033[1mAuthorization: token FAKEopaque123456\n' \
  | env -i PATH="${BASE_PATH}" node "${ROOT}/scripts/redact.js" > "${TMP}/out"
check "masked after a colour code" 'clean "${TMP}/out"'
printf 'http://localhost:3000?email=a@b.com walkthroughs_for_new_users_2026.md src/highs_and_lows_per_day.ts\n' > "${TMP}/plain"
env -i PATH="${BASE_PATH}" node "${ROOT}/scripts/redact.js" < "${TMP}/plain" > "${TMP}/plain.out"
check "ordinary text that resembles a credential is unchanged" 'cmp -s "${TMP}/plain" "${TMP}/plain.out"'

# --- a config value that breaks the quoting ---------------------------------
for answer in "export A='x\ny'\nexport DB='Kp9;FAKEsecondhalf'\nexport B='m\nn'\n" \
  "export A='x\ny'\nexport PW='correct FAKE-horse-battery staple'\nexport B='m\nn'\n" \
  "export A='x\ny'\nexport PW='abc\$FAKEtailsecret'\nexport B='m\nn'\n"; do
  printf "${answer}" > "${TMP}/answer"
  run_entry "${TMP}/gitstub:" "${FULL[@]}"
  check "broken quoting: fails without printing the value" '[ ${RC} -ne 0 ] && clean "${TMP}/out" && grep -q "could not load the exported variables" "${TMP}/out"'
done

# --- pass-through ----------------------------------------------------------
printf 'plain\r\nåäö – …\n\n  indented: https://github.com/a/b?x=1#y\nAuthorization: Bearer $TOKEN\nno newline at end' > "${TMP}/plain"
node "${ROOT}/scripts/redact.js" < "${TMP}/plain" > "${TMP}/plain.out"
check "text without credentials passes byte for byte" 'cmp -s "${TMP}/plain" "${TMP}/plain.out"'
printf 'a FAKEvalueåäö9999 b\n' | GIT_TOKEN='FAKEvalueåäö9999' node "${ROOT}/scripts/redact.js" > "${TMP}/out"
check "a non-ASCII credential is masked" '[ "$(cat "${TMP}/out")" = "a [REDACTED] b" ]'
printf 'FAKEoldToken1111' > "${TMP}/token"
( echo "FAKEoldToken1111"; sleep 0.5; printf 'FAKEnewToken2222' > "${TMP}/token"; echo "FAKEnewToken2222 FAKEoldToken1111" ) \
  | GIT_TOKEN_FILE="${TMP}/token" node "${ROOT}/scripts/redact.js" > "${TMP}/out"
check "a token refreshed during the run is masked" 'clean "${TMP}/out"'
START=$(date +%s)
node "${ROOT}/scripts/redact.js" --run -- sh -c 'sleep 30 & echo done; exit 3' > "${TMP}/out" 2>&1
RC=$?
check "a background process does not keep the run open" '[ ${RC} -eq 3 ] && [ $(( $(date +%s) - START )) -lt 15 ] && grep -qx done "${TMP}/out"'

# --- clone with real git -----------------------------------------------------
git init -q --bare "${TMP}/srv/acme/a.git"
git init -q "${TMP}/seed"
git -C "${TMP}/seed" -c user.email=t@example.invalid -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m seed
git -C "${TMP}/seed" push -q "${TMP}/srv/acme/a.git" HEAD:refs/heads/main 2>/dev/null
git -C "${TMP}/srv/acme/a.git" symbolic-ref HEAD refs/heads/main
node "${ROOT}/tests/git-server.js" "${TMP}/srv" FAKEgoodToken999 > "${TMP}/port" &
SRV_PID=$!
disown
for _ in $(seq 1 50); do [ -s "${TMP}/port" ] && break; sleep 0.1; done
HOSTPORT="127.0.0.1:$(cat "${TMP}/port")"

clone_case() { # url, extra env...
  local url="$1"; shift
  rm -rf "${TMP:?}/uc" "${TMP:?}/home"
  mkdir -p "${TMP}/home"
  run_entry "" SOURCE_URL="${url}" "$@"
}
for bad in "FAKEbadToken1234@" "oauth2:FAKEbadToken1234@" ""; do
  clone_case "http://${bad}${HOSTPORT}/acme/a.git"
  check "rejected token (${bad:-no userinfo}): clone fails with git's exit code" '[ ${RC} -eq 128 ]'
  check "rejected token (${bad:-no userinfo}): no token or userinfo in the log" 'clean "${TMP}/out" && ! grep -qE "^fatal.*://[^ /]*@" "${TMP}/out"'
done
clone_case "http://${HOSTPORT}/acme/a.git" GIT_TOKEN=FAKEwrongEnvToken
check "rejected GIT_TOKEN: no token in the log" '[ ${RC} -eq 128 ] && clean "${TMP}/out"'

for good in "FAKEgoodToken999@" "oauth2:FAKEgoodToken999@" "FAKEgoodToken999:x-oauth-basic@" "gitea-user:FAKEgood%54oken999@"; do
  clone_case "http://${good}${HOSTPORT}/acme/a.git#main"
  check "credentialed SOURCE_URL (${good%%:*}): clone works" 'grep -q "Repository cloned successfully" "${TMP}/out" && clean "${TMP}/out"'
  CFG="$(HOME="${TMP}/home" GIT_CONFIG_NOSYSTEM=1 git config --global --list; git -C "${TMP}/uc" remote -v; cat "${TMP}/uc/.git/config")"
  check "credentialed SOURCE_URL (${good%%:*}): no token in git config or remote" '! echo "${CFG}" | grep -q FAKE'
done
for other in GIT_TOKEN GITHUB_TOKEN; do
  clone_case "http://oauth2:FAKEgoodToken999@${HOSTPORT}/acme/a.git" "${other}=FAKEstaleToken000"
  check "user:password in SOURCE_URL wins over ${other}" 'grep -q "Repository cloned successfully" "${TMP}/out" && clean "${TMP}/out"'
done
# asks git for credentials for a host, with the URL ones bound to another or same
fill() { # host asked, host of SOURCE_URL
  printf 'protocol=http\nhost=%s\n\n' "$1" | env -i PATH="/usr/bin:/bin" HOME="${TMP}/home" GIT_CONFIG_NOSYSTEM=1 \
    GIT_TERMINAL_PROMPT=0 RUNNER_URL_SCHEME=http RUNNER_URL_HOST="$2" RUNNER_URL_USER=x RUNNER_URL_PASS=FAKEgoodToken999 \
    git credential fill 2>&1
}
clone_case "http://FAKEgoodToken999@${HOSTPORT}/acme/a.git"
check "the URL token is offered to its own host" 'fill "${HOSTPORT}" "${HOSTPORT}" | grep -qx "password=FAKEgoodToken999"'
check "the URL token is not offered to another host" '! fill other.example.invalid "${HOSTPORT}" | grep -q FAKE'
clone_case "http://FAKEgoodToken999@${HOSTPORT}/acme/a.git"
check "a push after the clone still authenticates" 'env -i PATH="/usr/bin:/bin" HOME="${TMP}/home" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 \
  RUNNER_URL_SCHEME=http RUNNER_URL_HOST="${HOSTPORT}" RUNNER_URL_USER=x RUNNER_URL_PASS=FAKEgoodToken999 \
  git -C "${TMP}/uc" ls-remote origin >/dev/null 2>&1'
clone_case "http://${HOSTPORT}/acme/a.git" GIT_TOKEN=FAKEgoodToken999
check "GIT_TOKEN with a bare URL still works" 'grep -q "Repository cloned successfully" "${TMP}/out"'

# characters that need care on the way to git
kill "${SRV_PID}" 2>/dev/null
: > "${TMP}/port"
node "${ROOT}/tests/git-server.js" "${TMP}/srv" 'FAKE%ss\nab\cd100%' > "${TMP}/port" &
SRV_PID=$!
disown
for _ in $(seq 1 50); do [ -s "${TMP}/port" ] && break; sleep 0.1; done
HOSTPORT="127.0.0.1:$(cat "${TMP}/port")"
for userinfo in 'u:FAKE%ss\nab\cd100%' 'u:FAKE%25ss%5Cnab%5Ccd100%25' 'FAKE%ss%5Cnab%5Ccd100%'; do
  clone_case "http://${userinfo}@${HOSTPORT}/acme/a.git"
  check "backslash and percent in the credential (${userinfo//FAKE/F-}): clone works" 'grep -q "Repository cloned successfully" "${TMP}/out" && clean "${TMP}/out"'
done
for host in "%31${HOSTPORT#1}" ; do
  clone_case "http://u:FAKE%25ss%5Cnab%5Ccd100%25@${host}/acme/a.git"
  check "percent-encoded host: clone works" 'grep -q "Repository cloned successfully" "${TMP}/out"'
done
clone_case "http://u:FAKEpassword@my_git.invalid:1/acme/a.git"
check "a host name with _ gets its credentials" 'fill my_git.invalid:1 my_git.invalid:1 | grep -qx "password=FAKEgoodToken999"'
kill "${SRV_PID}" 2>/dev/null
: > "${TMP}/port"
node "${ROOT}/tests/git-server.js" "${TMP}/srv" FAKEgoodToken999 > "${TMP}/port" &
SRV_PID=$!
disown
for _ in $(seq 1 50); do [ -s "${TMP}/port" ] && break; sleep 0.1; done
HOSTPORT="127.0.0.1:$(cat "${TMP}/port")"
clone_case "http://FAKEgoodToken999@${HOSTPORT}/acme/a.git" GIT_TOKEN_REFRESH=FAKEnonce12345 DEPLOY_MANAGER_URL=http://127.0.0.1:1
check "URL token with token refresh enabled: clone works" 'grep -q "Repository cloned successfully" "${TMP}/out" && clean "${TMP}/out"'

echo ""
echo "${PASSES} passed, ${FAILS} failed"
[ ${FAILS} -eq 0 ]
