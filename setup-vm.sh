#!/usr/bin/env bash
# NemoClaw Lab — VM pre-bake script
#
# Brings a fresh Ubuntu 24.04 LTS VM to the state participants land in for the
# NemoClaw / OpenClaw / OpenShell hands-on lab.
#
# After running this script, the VM has:
#   - Docker (≥ 26) running, current user in the 'docker' group
#   - nvm + Node.js v22.x via nvm
#   - NemoClaw source repo cloned at tag v0.0.34
#   - The 'nemoclaw' CLI built and linked into ~/.npm-global/bin
#   - An empty ~/.nemoclaw/ (no sandbox onboarded — that's lab Exercise 1)
#
# Run as a non-root user. Idempotent — safe to re-run.
#
# Usage:
#   bash setup-vm.sh
#
# Optional env vars:
#   NEMOCLAW_TAG=v0.0.34       # Pin a different NemoClaw tag
#   NODE_VERSION=22            # Pin a different Node major version
#   SKIP_PREPULL=1             # Don't pre-pull base Docker images
#
# OPTIONAL post-bake warmup (further reduces participant onboard time):
#   After this script completes, run a full nemoclaw onboard once with the
#   exact lab parameters (sandbox name 'warmup' is fine), let it finish
#   building, then run 'nemoclaw uninstall'. The Docker BuildKit layer cache
#   persists across uninstall, so participants' onboard skips the early build
#   steps. Net effect: participant onboard drops from ~20 min to ~10-12 min.

set -euo pipefail

NEMOCLAW_TAG="${NEMOCLAW_TAG:-v0.0.34}"
NODE_VERSION="${NODE_VERSION:-22}"
NVM_VERSION="${NVM_VERSION:-v0.40.1}"
REPO_DIR="${REPO_DIR:-$HOME/nemoclaw/NemoClaw-${NEMOCLAW_TAG}}"

# ─── helpers ─────────────────────────────────────────────────────────────────
log()  { printf "\033[1;32m▶\033[0m %s\n" "$*"; }
warn() { printf "\033[1;33m⚠\033[0m %s\n" "$*" >&2; }
err()  { printf "\033[1;31m✗\033[0m %s\n" "$*" >&2; exit 1; }
has()  { command -v "$1" >/dev/null 2>&1; }

# ─── 1. sanity ───────────────────────────────────────────────────────────────
if [[ "$EUID" -eq 0 ]]; then
  err "Don't run as root. Run as a regular user with sudo access."
fi

if [[ -f /etc/os-release ]]; then
  # shellcheck source=/dev/null
  . /etc/os-release
  if [[ "${ID:-}" != "ubuntu" ]] || [[ "${VERSION_ID:-}" != "24.04" ]]; then
    warn "Not Ubuntu 24.04 (detected: ${ID:-?} ${VERSION_ID:-?}). Continuing but YMMV."
  fi
fi

log "NemoClaw lab VM pre-bake starting (tag $NEMOCLAW_TAG, Node $NODE_VERSION)…"

# ─── 2. Docker & git (assumed pre-installed on the base image) ───────────────
if ! has docker; then
  err "docker not on PATH. The base VM image is expected to have Docker installed."
fi

if ! docker info >/dev/null 2>&1; then
  err "docker is installed but 'docker info' failed for $USER.
   Likely causes:
     - Docker daemon is not running   → 'sudo systemctl start docker'
     - You are not in the 'docker' group → 'sudo usermod -aG docker $USER' then log out/in"
fi

log "Docker reachable: $(docker --version)"

if ! has git; then
  err "git not on PATH. Install with 'sudo apt-get install -y git' and re-run."
fi

# ─── 3. nvm + Node ───────────────────────────────────────────────────────────
NVM_DIR="$HOME/.nvm"
export NVM_DIR

if [[ -s "$NVM_DIR/nvm.sh" ]]; then
  log "nvm already installed — sourcing it."
else
  log "Installing nvm $NVM_VERSION…"
  curl -fsSL "https://raw.githubusercontent.com/nvm-sh/nvm/$NVM_VERSION/install.sh" | bash
fi

# shellcheck source=/dev/null
. "$NVM_DIR/nvm.sh"

CURRENT_NODE="$(node -v 2>/dev/null || echo none)"
if [[ "$CURRENT_NODE" == v${NODE_VERSION}.* ]]; then
  log "Node $CURRENT_NODE already active — skipping install."
else
  log "Installing Node $NODE_VERSION via nvm…"
  # Some prior runs leave a 'prefix' line in ~/.npmrc that makes nvm refuse to
  # switch Node versions (it complains about an incompatible globalconfig).
  # Strip it; we set our own prefix in section 4.
  [[ -f "$HOME/.npmrc" ]] && sed -i '/^prefix=/d; /^globalconfig=/d' "$HOME/.npmrc" || true
  nvm install "$NODE_VERSION"
  nvm alias default "$NODE_VERSION"
  nvm use --delete-prefix default --silent
fi

# ─── 4. npm prefix (avoid sudo for npm link) ─────────────────────────────────
log "Configuring npm global prefix at \$HOME/.npm-global…"
mkdir -p "$HOME/.npm-global"
npm config set prefix "$HOME/.npm-global"
export PATH="$HOME/.npm-global/bin:$PATH"

# Persist PATH for future interactive shells (idempotent)
if ! grep -qF '.npm-global/bin' "$HOME/.bashrc" 2>/dev/null; then
  printf '\nexport PATH="$HOME/.npm-global/bin:$PATH"\n' >> "$HOME/.bashrc"
fi

# ─── 5. Clone NemoClaw at the pinned tag ─────────────────────────────────────
mkdir -p "$(dirname "$REPO_DIR")"
if [[ -d "$REPO_DIR/.git" ]]; then
  log "Repo already present at $REPO_DIR — skipping clone."
else
  log "Cloning NVIDIA/NemoClaw at tag $NEMOCLAW_TAG into $REPO_DIR…"
  git clone --depth 1 --branch "$NEMOCLAW_TAG" \
    https://github.com/NVIDIA/NemoClaw.git "$REPO_DIR"
fi

# ─── 6. Build & link the nemoclaw CLI ────────────────────────────────────────
log "Installing root dependencies (npm install --ignore-scripts)…"
cd "$REPO_DIR"
npm install --ignore-scripts

log "Building the nemoclaw plugin…"
cd "$REPO_DIR/nemoclaw"
npm install --ignore-scripts
npm run build

log "Linking nemoclaw CLI globally (npm link, no sudo)…"
cd "$REPO_DIR"
npm link

# ─── 7. Pre-pull base Docker images (saves ~3 min during onboard) ────────────
if [[ "${SKIP_PREPULL:-}" == "1" ]]; then
  warn "SKIP_PREPULL=1 — skipping image pre-pull. First onboard will be slower."
else
  log "Pre-pulling base Docker images…"

  # OpenShell cluster gateway — used in onboard phase 2
  docker pull ghcr.io/nvidia/openshell/cluster:0.0.36 \
    || warn "cluster image pull failed (network?). Onboard will retry."

  # Builder/base images for sandbox Dockerfile — used in onboard phase 6
  docker pull node:22-slim \
    || warn "node:22-slim pull failed."
  docker pull ubuntu:24.04 \
    || warn "ubuntu:24.04 pull failed."

  # Sandbox base image — onboard pulls :latest from GHCR at runtime
  # (per .github/actions/resolve-sandbox-base-image/action.yaml). Pre-pulling
  # the same tag now saves ~30-60s during participant onboard.
  docker pull ghcr.io/nvidia/nemoclaw/sandbox-base:latest \
    || warn "sandbox-base pull failed. Onboard will retry."
fi

# ─── 8. Verify ───────────────────────────────────────────────────────────────
log "Verifying installation…"

has nemoclaw || err "nemoclaw not on PATH after link. Check \$HOME/.npm-global/bin and \$PATH."

VERSION_OUTPUT="$(nemoclaw --version 2>&1 || true)"
if [[ "$VERSION_OUTPUT" != *"${NEMOCLAW_TAG#v}"* ]]; then
  err "Unexpected nemoclaw version: '$VERSION_OUTPUT' (expected ${NEMOCLAW_TAG#v})"
fi

# Confirm sandbox state is clean (no onboarded sandbox)
if [[ -f "$HOME/.nemoclaw/sandboxes.json" ]]; then
  warn "~/.nemoclaw/sandboxes.json exists — VM is NOT in the clean pre-onboard state."
  warn "If you want a fresh image for the lab, run 'nemoclaw uninstall' before re-baking."
fi

# ─── 9. summary ──────────────────────────────────────────────────────────────
echo
log "✅ Pre-bake complete."
printf "    Docker  : %s\n" "$(docker --version)"
printf "    Node    : %s\n" "$(node -v)"
printf "    npm     : %s\n" "$(npm -v)"
printf "    Repo    : %s\n" "$REPO_DIR"
printf "    CLI     : %s (%s)\n" "$(command -v nemoclaw)" "$VERSION_OUTPUT"
printf "    State   : ~/.nemoclaw/ %s\n" "$([[ -f "$HOME/.nemoclaw/sandboxes.json" ]] && echo 'has prior sandbox state' || echo 'is clean')"
echo
log "Next step for the participant: run 'nemoclaw onboard' (lab Exercise 1)."
echo
log "OPTIONAL — to further speed up the participant's first onboard:"
log "  1. Run 'nemoclaw onboard' once now with the lab parameters"
log "     (provider 3, base URL http://10.79.253.114:11434/v1, model qwen3.5:35b,"
log "      api key 'ollama', sandbox name 'warmup', accept defaults for the rest)."
log "  2. After it finishes, run 'nemoclaw uninstall'."
log "  This populates the Docker BuildKit layer cache so participants skip"
log "  the early build steps. Net effect: ~20 min onboard → ~10-12 min."
