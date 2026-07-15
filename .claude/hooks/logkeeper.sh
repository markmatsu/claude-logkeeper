#!/usr/bin/env bash
# logkeeper: Claude Code hook (Stop / SessionEnd)
# Saves conversation history to a private GitHub repo in two layers:
#   raw/<repo>/<session>.jsonl.age          full jsonl, age-encrypted (for restore)
#   transcripts/<repo>/<date>-<session>.md  user/assistant text only, plaintext (for reading)
#
# Configuration (env vars take precedence over files):
#   LOGKEEPER_REPO    destination repo "owner/name"   (or .claude/logkeeper.conf)
#   LOGKEEPER_PUBKEY  age recipient public key(s),    (or .claude/logkeeper.pub)
#                     multiple keys separated by whitespace or newlines
#   LOGKEEPER_GH_TOKEN  dedicated PAT for pushing to the logs repo (preferred).
#                       Use this instead of GH_TOKEN so logkeeper's credentials
#                       don't hijack your normal git/gh operations. GH_TOKEN and
#                       GITHUB_TOKEN are still accepted as fallbacks.
set -euo pipefail

err()  { echo "logkeeper [ERROR] $*" >&2; }
warn() { echo "logkeeper [WARN]  $*" >&2; }
info() { echo "logkeeper: $*" >&2; }

# --- 0. Hook input (stdin JSON) ---------------------------------------------
INPUT="$(cat || true)"
TRANSCRIPT_PATH="$(jq -r '.transcript_path // empty' <<<"${INPUT}" 2>/dev/null || true)"
SESSION_ID="$(jq -r '.session_id // empty' <<<"${INPUT}" 2>/dev/null || true)"

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(pwd)}"
CONF="${PROJECT_DIR}/.claude/logkeeper.conf"
PUBKEY_FILE="${PROJECT_DIR}/.claude/logkeeper.pub"

# --- 1. Hard prerequisites (nothing can be saved without these) --------------
for cmd in jq age git curl; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    err "'${cmd}' not found. Install it first"
    err "  (Debian/Ubuntu: sudo apt-get install -y ${cmd} / macOS: brew install ${cmd})"
    exit 1
  fi
done

# Destination repo: env var takes precedence, then conf file.
if [[ -z "${LOGKEEPER_REPO:-}" && -f "${CONF}" ]]; then
  # shellcheck disable=SC1090
  source "${CONF}"
fi
if [[ -z "${LOGKEEPER_REPO:-}" || "${LOGKEEPER_REPO}" == *"YOUR_GITHUB_USERNAME"* ]]; then
  err "LOGKEEPER_REPO is not configured."
  err "  Set the LOGKEEPER_REPO env var (e.g. a Codespaces secret) to \"owner/claude-logs\","
  err "  or edit ${CONF}."
  exit 1
fi

if [[ -z "${TRANSCRIPT_PATH}" || ! -f "${TRANSCRIPT_PATH}" ]]; then
  info "no transcript found, skipping (${TRANSCRIPT_PATH:-<empty>})"
  exit 0
fi

# --- 2. Refuse to save if the destination repo is public ---------------------
# With gh authenticated we get an exact answer. Otherwise, an unauthenticated
# API call returning 200 proves the repo is public, so we refuse; 404 means
# "private or nonexistent", which we allow through (push will fail loudly if
# the repo doesn't exist).
check_private() {
  local repo="$1" vis code
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    vis="$(gh repo view "${repo}" --json visibility -q .visibility 2>/dev/null || echo UNKNOWN)"
    case "${vis}" in
      PRIVATE|INTERNAL) return 0 ;;
      PUBLIC)           return 1 ;;
    esac
  fi
  code="$(curl -s -o /dev/null -w '%{http_code}' "https://api.github.com/repos/${repo}" || echo 000)"
  [[ "${code}" == "200" ]] && return 1
  return 0
}

if ! check_private "${LOGKEEPER_REPO}"; then
  err "destination ${LOGKEEPER_REPO} is PUBLIC. Nothing was saved."
  err "  Point LOGKEEPER_REPO at a private repository."
  exit 1
fi

# --- 3. Resolve recipient keys (env var first, then file) --------------------
# If no valid key is found we degrade gracefully: the plaintext transcript is
# still saved, and an error note is written to raw/ in place of the encrypted
# jsonl, so the problem is visible in the logs repo itself (error output in a
# Codespaces terminal is easy to miss).
RECIPIENTS=()
if [[ -n "${LOGKEEPER_PUBKEY:-}" ]]; then
  while IFS= read -r key; do
    [[ "${key}" =~ ^(age1|ssh-) ]] && RECIPIENTS+=("${key}")
  done < <(tr ' \t' '\n' <<<"${LOGKEEPER_PUBKEY}")
fi
if [[ ${#RECIPIENTS[@]} -eq 0 && -f "${PUBKEY_FILE}" ]]; then
  while IFS= read -r key; do
    RECIPIENTS+=("${key}")
  done < <(grep -E '^(age1|ssh-)' "${PUBKEY_FILE}" || true)
fi

KEY_ERROR=""
if [[ ${#RECIPIENTS[@]} -eq 0 ]]; then
  KEY_ERROR="No valid age recipient key found. Checked: LOGKEEPER_PUBKEY env var, ${PUBKEY_FILE}.
To fix: on a trusted local machine run 'age-keygen -o ~/.config/age/logkeeper.txt',
then put the 'age1...' PUBLIC key into the LOGKEEPER_PUBKEY env var (e.g. a
Codespaces secret) or into .claude/logkeeper.pub. Never commit the secret key.
Until fixed, only plaintext transcripts are being saved; the full encrypted
jsonl (needed for 'claude --resume' restore) is NOT being backed up."
  warn "no valid recipient key; saving plaintext transcript only (see raw/ for details)"
fi

# --- 4. Extract plaintext transcript ------------------------------------------
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

REPO_NAME="$(basename "$(git -C "${PROJECT_DIR}" rev-parse --show-toplevel 2>/dev/null || echo "${PROJECT_DIR}")")"
DATE="$(date +%Y-%m-%d)"
SID="${SESSION_ID:-$(basename "${TRANSCRIPT_PATH}" .jsonl)}"
MD_NAME="${DATE}-${SID}.md"

MD="${WORK}/${MD_NAME}"
{
  echo "# ${REPO_NAME} — session ${SID} (${DATE})"
  echo
  # Keep only user messages and assistant text. Drop all tool_use / tool_result
  # blocks (this is where file contents, command output, and therefore secrets
  # end up). The jsonl format is internal and unversioned, so unknown types are
  # silently ignored for forward compatibility.
  jq -r '
    select(.type == "user" or .type == "assistant") |
    .message.content as $c |
    if .type == "user" then
      if ($c | type) == "string" then "## 👤 User\n\n\($c)\n"
      else (($c[]? | select(.type == "text") | "## 👤 User\n\n\(.text)\n") // empty)
      end
    else
      (($c[]? | select(.type == "text") | "## 🤖 Claude\n\n\(.text)\n") // empty)
    end
  ' "${TRANSCRIPT_PATH}" 2>/dev/null || true
} > "${MD}"

if ! grep -q '^## ' "${MD}"; then
  info "empty conversation (or nothing extractable), skipping"
  exit 0
fi

# --- 5. Encrypt the full jsonl (or record why we could not) -------------------
RAW_NAME="${SID}.jsonl.age"
if [[ -z "${KEY_ERROR}" ]]; then
  AGE_ARGS=()
  for key in "${RECIPIENTS[@]}"; do AGE_ARGS+=(-r "${key}"); done
  if ! age "${AGE_ARGS[@]}" -o "${WORK}/${RAW_NAME}" "${TRANSCRIPT_PATH}" 2>"${WORK}/age.err"; then
    KEY_ERROR="age encryption failed: $(cat "${WORK}/age.err" 2>/dev/null || echo unknown error)
Check that every key in LOGKEEPER_PUBKEY / .claude/logkeeper.pub is a valid
age recipient (starts with 'age1' or 'ssh-')."
    warn "encryption failed; saving plaintext transcript only (see raw/ for details)"
  fi
fi
if [[ -n "${KEY_ERROR}" ]]; then
  RAW_NAME="${SID}.ENCRYPTION-ERROR.txt"
  {
    echo "logkeeper could not encrypt the full jsonl for this session."
    echo "session: ${SID}"
    echo "date:    $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo
    echo "${KEY_ERROR}"
  } > "${WORK}/${RAW_NAME}"
fi

# --- 6. Push to the logs repository -------------------------------------------
# Resolve an authenticated HTTPS URL. Preference order:
#   1. LOGKEEPER_GH_TOKEN  (dedicated PAT for the logs repo)  -> embed in URL
#   2. GH_TOKEN / GITHUB_TOKEN                                -> embed in URL
#   3. token from `gh auth token`                            -> embed in URL
#   4. plain URL (relies on git credentials / repositories permission block)
#
# Use LOGKEEPER_GH_TOKEN in preference to GH_TOKEN. Setting a Codespaces secret
# named GH_TOKEN makes both `gh` and `git` use it for ALL operations, which
# hijacks pushes to your normal working repo if the PAT isn't scoped to it.
# A dedicated LOGKEEPER_GH_TOKEN keeps logkeeper's credentials isolated: your
# everyday `git push` keeps using the default Codespaces token, and only this
# hook uses the logs-repo PAT.
REMOTE_URL="https://github.com/${LOGKEEPER_REPO}.git"
AUTH_TOKEN="${LOGKEEPER_GH_TOKEN:-${GH_TOKEN:-${GITHUB_TOKEN:-}}}"
if [[ -z "${AUTH_TOKEN}" ]] && command -v gh >/dev/null 2>&1; then
  AUTH_TOKEN="$(gh auth token 2>/dev/null || true)"
fi
if [[ -n "${AUTH_TOKEN}" ]]; then
  REMOTE_URL="https://x-access-token:${AUTH_TOKEN}@github.com/${LOGKEEPER_REPO}.git"
fi

CLONE="${WORK}/logs"
if ! git clone --quiet --depth 1 "${REMOTE_URL}" "${CLONE}" 2>"${WORK}/clone.err"; then
  err "cannot clone logs repo: ${LOGKEEPER_REPO}"
  err "  $(cat "${WORK}/clone.err" 2>/dev/null | tail -1)"
  err "  Ensure LOGKEEPER_GH_TOKEN (or GH_TOKEN) is a fine-grained PAT with"
  err "  Contents:write on ${LOGKEEPER_REPO}, and that the secret has Repository"
  err "  access granted to this project repo."
  exit 1
fi

mkdir -p "${CLONE}/transcripts/${REPO_NAME}" "${CLONE}/raw/${REPO_NAME}"
cp "${MD}"                "${CLONE}/transcripts/${REPO_NAME}/${MD_NAME}"
cp "${WORK}/${RAW_NAME}"  "${CLONE}/raw/${REPO_NAME}/${RAW_NAME}"
# If encryption recovered after a previous failure, clean up the stale error note.
if [[ "${RAW_NAME}" == *.jsonl.age ]]; then
  rm -f "${CLONE}/raw/${REPO_NAME}/${SID}.ENCRYPTION-ERROR.txt"
fi

# Update index.json for the viewer (same session is replaced -> idempotent).
INDEX="${CLONE}/index.json"
[[ -f "${INDEX}" ]] || echo '[]' > "${INDEX}"
jq --arg repo "${REPO_NAME}" --arg sid "${SID}" --arg date "${DATE}" \
   --arg md  "transcripts/${REPO_NAME}/${MD_NAME}" \
   --arg raw "raw/${REPO_NAME}/${RAW_NAME}" \
   --argjson enc "$([[ "${RAW_NAME}" == *.jsonl.age ]] && echo true || echo false)" \
   'map(select(.session != $sid)) + [{session:$sid, repo:$repo, date:$date, transcript:$md, raw:$raw, encrypted:$enc}]' \
   "${INDEX}" > "${INDEX}.tmp" && mv "${INDEX}.tmp" "${INDEX}"

cd "${CLONE}"
git add -A
if git diff --cached --quiet; then
  info "no changes (already saved)"
  exit 0
fi
git -c user.name="logkeeper" -c user.email="logkeeper@localhost" \
    commit --quiet -m "log: ${REPO_NAME} ${DATE} session ${SID}"
# First push into a brand-new (empty) repo has no upstream branch yet; set it.
BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"
if ! git push --quiet -u origin "${BRANCH}" 2>"${WORK}/push.err"; then
  err "push failed. $(cat "${WORK}/push.err" 2>/dev/null | tail -1)"
  err "  Check that LOGKEEPER_GH_TOKEN (or GH_TOKEN) has Contents:write on ${LOGKEEPER_REPO}."
  exit 1
fi

info "saved -> ${LOGKEEPER_REPO} (${MD_NAME})"
