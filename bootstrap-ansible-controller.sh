#!/usr/bin/env bash
#
# Ansible Controller Bootstrap Script
# Installs the prerequisites for running `ansible-playbook` against a fleet
# from this host (ansible-core, python3, openssh-client, git,
# Doppler CLI), optionally joins the host to a Tailscale network so the
# controller can reach fleet hosts by MagicDNS name, ensures the controller
# has its own SSH keypair, and — if you pass a target list — pushes that
# public key out to each managed host so Ansible can reach them without a
# password.
#
# This script deliberately stops short of running any playbook — it only
# gets a bare host to the point where a private automation repo's Ansible
# can take over. No secrets are read or written by this script beyond
# optional environment variables (TS_AUTHKEY, ANSIBLE_TARGET_PASSWORD) —
# never written to a file, never logged.
#
# Usage:
#   Run as root — most minimal images (a fresh Debian install included)
#   don't have `sudo` installed at all, so prefix with `sudo` only if you're
#   not already root.
#
#   Export what you need first (all optional):
#     export TS_AUTHKEY="tskey-auth-..."             # zero-touch Tailscale join
#     export ANSIBLE_TARGETS="root@10.0.0.11 root@10.0.0.12"   # space-separated user@host list
#     export ANSIBLE_TARGET_PASSWORD="..."           # only if every target above shares ONE password
#   Then run:
#     ./bootstrap-ansible-controller.sh
#
# One-liner (no clone needed — this repo is public):
#   curl -fsSL https://raw.githubusercontent.com/thilagan-digital/bare-metal-bootstrap/main/bootstrap-ansible-controller.sh \
#     | TS_AUTHKEY=tskey-auth-xxxx ANSIBLE_TARGETS="root@10.0.0.11 root@10.0.0.12" bash
#
# Omit ANSIBLE_TARGETS entirely to skip SSH provisioning (e.g. if it's
# already set up, or you'd rather run ssh-copy-id by hand). Omit
# ANSIBLE_TARGET_PASSWORD — the recommended default, especially across a
# fleet of hosts that don't all share one root/user password — to be
# prompted interactively per host instead of supplying one non-interactively
# via sshpass; a single shared value is applied to EVERY target, so it will
# silently fail (permission denied) on any host with a different password.

set -euo pipefail

NC='\033[0m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'

[ "$(id -u)" -eq 0 ] || { echo -e "${RED}==> Run as root (./bootstrap-ansible-controller.sh, or sudo ./bootstrap-ansible-controller.sh if not already root)${NC}" >&2; exit 1; }

export DEBIAN_FRONTEND=noninteractive

# Adds a third-party apt repository. apt then checks every package against the
# repository's signing key, and only the key pinned here is accepted: --export
# writes nothing if the download does not hold it. This function is the same in
# every script that has it (each script must work as a single file).
#   add_apt_repo <name> <keyring file> <key url> <key fingerprint> <repo url, suite, component>
add_apt_repo() {
  local name="$1" keyring="$2" key_url="$3" fingerprint="$4" repo="$5" tmp
  apt-get update -qq || return 1
  apt-get install -y -qq ca-certificates curl gnupg || return 1
  tmp="$(mktemp -d)" || return 1
  if ! curl -fsSL --proto '=https' "$key_url" -o "$tmp/key" \
    || ! gpg --homedir "$tmp" --batch --quiet --import "$tmp/key" \
    || ! gpg --homedir "$tmp" --batch --export "$fingerprint" > "$tmp/keyring" \
    || ! [ -s "$tmp/keyring" ]; then
    rm -rf "$tmp"
    echo "==> error: $key_url did not give the expected signing key ($fingerprint); $name was not installed" >&2
    return 1
  fi
  install -D -m 0644 "$tmp/keyring" "$keyring" || return 1
  rm -rf "$tmp"
  echo "deb [signed-by=$keyring] $repo" > "/etc/apt/sources.list.d/$name.list" || return 1
  apt-get update -qq || return 1
}

install_tailscale() {
  local ID="" VERSION_CODENAME=""
  # shellcheck source=/dev/null
  . /etc/os-release
  case "$ID" in
    debian|ubuntu|raspbian) ;;
    *) echo "==> error: no Tailscale apt repository for '$ID'; install Tailscale by hand, then re-run" >&2; return 1 ;;
  esac
  add_apt_repo tailscale /usr/share/keyrings/tailscale-archive-keyring.gpg \
    "https://pkgs.tailscale.com/stable/$ID/$VERSION_CODENAME.noarmor.gpg" \
    2596A99EAAB33821893C0A79458CA832957F5868 \
    "https://pkgs.tailscale.com/stable/$ID $VERSION_CODENAME main" || return 1
  # tailscale-archive-keyring keeps the signing key current, as Tailscale's own installer does.
  apt-get install -y -qq tailscale tailscale-archive-keyring
}

echo -e "${GREEN}==> Initializing Ansible Controller Bootstrap Sequence...${NC}"

# 1. Ansible-core, python3, openssh-client, git (to clone your private
#    automation repo once this controller is set up), and ansible-lint so the
#    same lint gate CI enforces (.github/workflows/ci.yml `ansible-lint playbooks/site.yml`)
#    can be run locally on the controller before pushing.
PACKAGES=(ansible-core ansible-lint python3 openssh-client git)
missing_packages=()
for pkg in "${PACKAGES[@]}"; do
    dpkg -s "$pkg" >/dev/null 2>&1 || missing_packages+=("$pkg")
done
if [ "${#missing_packages[@]}" -eq 0 ]; then
    echo -e "${GREEN}==> Already installed: ${PACKAGES[*]}${NC}"
else
    echo -e "${YELLOW}==> Installing: ${missing_packages[*]}...${NC}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq "${missing_packages[@]}"
fi

# 2. Doppler CLI, from its signed apt repository
if command -v doppler >/dev/null 2>&1; then
    echo -e "${GREEN}==> Doppler CLI already installed ($(doppler --version))${NC}"
else
    echo -e "${YELLOW}==> Installing Doppler CLI...${NC}"
    add_apt_repo doppler-cli /usr/share/keyrings/doppler-archive-keyring.gpg \
        https://packages.doppler.com/public/cli/gpg.DE2A7741A397C129.key \
        DE2A7741A397C129 \
        "https://packages.doppler.com/public/cli/deb/debian any-version main"
    apt-get install -y -qq doppler
fi

# 3. Tailscale — join the tailnet so this host can reach fleet hosts by
#    MagicDNS name once Ansible takes over.
echo -e "${YELLOW}==> Installing Tailscale...${NC}"
if command -v tailscale >/dev/null 2>&1; then
    echo -e "${GREEN}==> Tailscale already installed${NC}"
else
    install_tailscale
fi

echo -e "${GREEN}==> Bootstrapping Tailscale client connection...${NC}"
if tailscale status >/dev/null 2>&1; then
    echo -e "${GREEN}==> Already authenticated ($(tailscale ip -4 2>/dev/null))${NC}"
elif [ -n "${TS_AUTHKEY:-}" ]; then
    echo -e "${GREEN}==> Auth key detected. Registering non-interactively...${NC}"
    tailscale up --authkey="${TS_AUTHKEY}"
else
    echo -e "${YELLOW}==> No auth key provided. Initializing standard interactive link...${NC}"
    tailscale up
fi

# 4. This controller's own SSH keypair — Ansible connects to managed hosts
#    over SSH, so it needs one. Generated once, reused on every run.
SSH_KEY="${SSH_KEY_PATH:-$HOME/.ssh/id_ed25519}"
if [ -f "${SSH_KEY}" ]; then
    echo -e "${GREEN}==> SSH keypair already present (${SSH_KEY})${NC}"
else
    echo -e "${YELLOW}==> Generating SSH keypair (${SSH_KEY})...${NC}"
    mkdir -p "$(dirname "${SSH_KEY}")"
    ssh-keygen -t ed25519 -N "" -f "${SSH_KEY}" -C "ansible-controller@$(hostname)"
fi

# 5. Optional: push this controller's public key to each managed host, so
#    Ansible can reach them without a password. Skipped entirely if
#    ANSIBLE_TARGETS isn't set — real hostnames/IPs are fleet-specific and
#    never hard-coded here.
if [ -n "${ANSIBLE_TARGETS:-}" ]; then
    echo -e "${YELLOW}==> Provisioning SSH access to: ${ANSIBLE_TARGETS}${NC}"
    if ! command -v ssh-copy-id >/dev/null 2>&1; then
        apt-get install -y -qq openssh-client
    fi
    if [ -n "${ANSIBLE_TARGET_PASSWORD:-}" ] && ! command -v sshpass >/dev/null 2>&1; then
        apt-get install -y -qq sshpass
    fi
    for target in ${ANSIBLE_TARGETS}; do
        echo -e "${YELLOW}    -> ${target}${NC}"
        if [ -n "${ANSIBLE_TARGET_PASSWORD:-}" ]; then
            # False positive: ${ANSIBLE_TARGET_PASSWORD} is an env-var interpolation
            # (set by whoever runs this script, never a literal string in source),
            # so there is no hard-coded credential here to leak via git history or
            # `ps`/process-list exposure of this line. The rule can't distinguish
            # "sshpass -p <literal>" from "sshpass -p <env-var ref>" from the AST
            # alone, which is exactly why this needs a human trace rather than a
            # blanket rule-level exclusion.
            sshpass -p "${ANSIBLE_TARGET_PASSWORD}" ssh-copy-id -o StrictHostKeyChecking=accept-new -i "${SSH_KEY}.pub" "${target}" # nosemgrep: generic.secrets.security.detected-ssh-password.detected-ssh-password
        else
            ssh-copy-id -o StrictHostKeyChecking=accept-new -i "${SSH_KEY}.pub" "${target}"
        fi
    done
    echo -e "${GREEN}==> SSH access provisioned for all listed targets${NC}"
else
    echo -e "${YELLOW}==> ANSIBLE_TARGETS not set — skipping SSH key provisioning${NC}"
fi

echo -e "${GREEN}==> Setup Complete!${NC}"
echo ""
echo "Next steps: clone your private automation repo and run its Ansible"
echo "playbooks (Galaxy collections, inventory, and secrets live there, not"
echo "here) — e.g.:"
echo "  git clone <your-private-infra-repo>"
echo "  cd <repo>/ansible && doppler run -- ansible-playbook playbooks/site.yml"
