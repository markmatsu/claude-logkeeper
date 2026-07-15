#!/usr/bin/env bash
# Runs once when the Codespace / devcontainer is created.
# Note: intentionally NOT using `set -e`. Some base images (e.g. the Codespaces
# "universal" image) ship a broken third-party apt repo (an expired yarn GPG
# key), which makes `apt-get update` exit non-zero even though the packages we
# need are available. We must not let that abort the whole setup.

install_pkgs() {
  local sudo=""
  command -v sudo >/dev/null 2>&1 && sudo="sudo"

  # Refresh apt metadata, but don't die if one repo (e.g. yarn) fails to verify.
  ${sudo} apt-get update -y || echo "logkeeper: apt-get update reported errors (continuing)"

  # Install age and jq if missing. Fall back to tolerating unsigned repos only
  # if the normal install fails.
  if ! command -v age >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    if ! ${sudo} apt-get install -y age jq; then
      echo "logkeeper: retrying install while tolerating unsigned repos..."
      ${sudo} apt-get -o Acquire::AllowInsecureRepositories=true \
                      --allow-unauthenticated install -y age jq \
        || echo "logkeeper: WARNING could not install age/jq via apt"
    fi
  fi
}

install_pkgs

# Make hook scripts executable.
chmod +x .claude/hooks/*.sh 2>/dev/null || true

# Report final state so failures are visible but non-fatal.
missing=""
command -v age >/dev/null 2>&1 || missing="${missing} age"
command -v jq  >/dev/null 2>&1 || missing="${missing} jq"
if [ -n "${missing}" ]; then
  echo "logkeeper: WARNING these tools are still missing:${missing}"
  echo "  Install them manually, e.g.: sudo apt-get install -y${missing}"
else
  echo "logkeeper: setup complete (age, jq ready; hook executable)"
fi

if [ -z "${LOGKEEPER_REPO:-}" ]; then
  echo "  NOTE: LOGKEEPER_REPO env var is not set — set a Codespaces secret or edit .claude/logkeeper.conf"
fi
if [ -z "${LOGKEEPER_PUBKEY:-}" ]; then
  echo "  NOTE: LOGKEEPER_PUBKEY env var is not set — set a Codespaces secret or edit .claude/logkeeper.pub"
fi

# Always exit 0: a setup hiccup must never leave the Codespace in a failed state.
exit 0
