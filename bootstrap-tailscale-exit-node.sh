#!/usr/bin/env bash
#
# Tailscale Exit Node Bootstrap Script
# Turns this host (a Raspberry Pi, a cloud VM, any Debian/Ubuntu box) into a
# Tailscale exit node: installs Tailscale, enables IP forwarding, brings the
# node up advertising --advertise-exit-node, tunes UDP GRO forwarding for
# throughput, and installs fail2ban + unattended-upgrades.
#
# Idempotent: safe to run more than once.
#
# Usage:
#   Export your key first (optional for zero-touch headless setup):
#     export TS_AUTHKEY="tskey-auth-..."
#   Optionally override the tailnet hostname (defaults to this host's own):
#     export TS_HOSTNAME="pi-exitnode"
#   Then run:
#     ./bootstrap-tailscale-exit-node.sh
#
# One-liner (no clone needed — this repo is public). The key is read at a
# silent prompt, not passed as `sudo TS_AUTHKEY=...`, which sudo would log:
#   read -rs TS_AUTHKEY && export TS_AUTHKEY
#   curl -fsSL https://raw.githubusercontent.com/thilagan-digital/bare-metal-bootstrap/main/bootstrap-tailscale-exit-node.sh \
#     | sudo --preserve-env=TS_AUTHKEY bash
#
# After running: approve the exit node in the Tailscale admin console
# (https://login.tailscale.com/admin/machines -> this node -> Edit route
# settings -> Use as exit node), and disable key expiry for it — Tailscale
# fail-closes an exit node's route once its key expires.

set -euo pipefail

NC='\033[0m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'

log()  { echo -e "${GREEN}==> $*${NC}"; }
warn() { echo -e "${YELLOW}==> warning: $*${NC}" >&2; }
die()  { echo -e "${RED}==> error: $*${NC}" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run as root (./bootstrap-tailscale-exit-node.sh, or sudo ./bootstrap-tailscale-exit-node.sh if not already root)"

SYSCTL_FILE="/etc/sysctl.d/99-tailscale.conf"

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

echo -e "${GREEN}==> Initializing Tailscale Exit Node Bootstrap Sequence...${NC}"

# Default the tailnet name to the machine's own (short) hostname rather than
# hardcoding one, so the same script deploys anywhere unchanged. Override
# with TS_HOSTNAME when the tailnet name should differ from the OS hostname.
TS_HOSTNAME="${TS_HOSTNAME:-$(hostname -s 2>/dev/null || hostname)}"
[ -n "$TS_HOSTNAME" ] || die "could not determine this host's hostname; set TS_HOSTNAME explicitly"

# 1. Install Tailscale from its signed apt repository.
if command -v tailscale >/dev/null 2>&1; then
  log "Tailscale already installed ($(tailscale version | head -n1))"
else
  log "Installing Tailscale..."
  install_tailscale
fi

# 2. Enable IPv4 + IPv6 forwarding (required for exit-node routing).
log "Enabling IP forwarding..."
cat > "$SYSCTL_FILE" <<'EOF'
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
EOF
sysctl -p "$SYSCTL_FILE" >/dev/null

# 3. Bring the node up as an exit node.
log "Bringing up Tailscale as an exit node (hostname: $TS_HOSTNAME)..."
up_args=(
  --advertise-exit-node
  --hostname="$TS_HOSTNAME"
  --ssh
)
if [ -n "${TS_AUTHKEY:-}" ]; then
  up_args+=(--authkey="$TS_AUTHKEY")
fi
tailscale up "${up_args[@]}"

# 4. Tune UDP GRO forwarding for exit-node throughput (best-effort).
# See https://tailscale.com/s/ethtool-config-udp-gro — without this, Tailscale
# warns that UDP forwarding (used by the WireGuard data path) runs below
# capacity on the primary interface. Applied now, and reapplied by a
# networkd-dispatcher hook so it survives reboots/interface renegotiation.
if command -v ethtool >/dev/null 2>&1; then
  log "Tuning UDP GRO forwarding for exit-node throughput..."
  DISPATCH_DIR="/etc/networkd-dispatcher/routable.d"
  HOOK="$DISPATCH_DIR/50-tailscale-udp-gro"
  IFACE="$(ip -o route show default 2>/dev/null | awk '{print $5; exit}')"
  if [ -n "$IFACE" ]; then
    ethtool -K "$IFACE" rx-udp-gro-forwarding on rx-gro-list off \
      || warn "could not tune UDP GRO forwarding on $IFACE"
  else
    warn "could not determine default interface; skipping UDP GRO tuning"
  fi
  if [ -d "$DISPATCH_DIR" ]; then
    cat > "$HOOK" <<'HOOKEOF'
#!/usr/bin/env bash
# Apply Tailscale's recommended UDP GRO forwarding tweak whenever the
# interface comes up. See https://tailscale.com/s/ethtool-config-udp-gro
set -eu
[ -n "${IFACE:-}" ] || exit 0
command -v ethtool >/dev/null 2>&1 || exit 0
ethtool -K "$IFACE" rx-udp-gro-forwarding on rx-gro-list off 2>/dev/null || true
HOOKEOF
    chmod +x "$HOOK"
  else
    warn "networkd-dispatcher not present; UDP GRO tuning won't survive reboot"
  fi
else
  warn "ethtool not installed; skipping UDP GRO tuning"
fi

# 5. Ensure exit-node egress survives firewall churn (best-effort, ufw only).
# Where ufw is active its default FORWARD policy is DROP, so exit traffic is
# only forwarded because Tailscale's own ts-forward chain ACCEPTs it *ahead*
# of that drop. If ts-forward is ever flushed or reordered (a `ufw reload`, a
# tailscaled restart), egress would fall through to the DROP. Adding an
# explicit rule in ufw's own forward chain makes tunnel->WAN egress no longer
# depend on ts-forward's position. Only the outbound direction is added:
# return traffic is already covered by ufw's ESTABLISHED,RELATED forward
# accept, and adding the reverse would let the internet initiate into tunnel
# clients on an internet-facing box. No-op where ufw isn't installed/active.
if command -v ufw >/dev/null 2>&1 && grep -q "Status: active" <<<"$(ufw status 2>/dev/null)"; then
  WAN_IFACE="$(ip -o route show default 2>/dev/null | awk '{print $5; exit}')"
  if [ -n "$WAN_IFACE" ]; then
    log "Allowing tailscale0 -> $WAN_IFACE forwarding in ufw (exit-node egress)..."
    ufw route allow in on tailscale0 out on "$WAN_IFACE" \
      || warn "could not add ufw route rule for exit-node egress"
  else
    warn "could not determine WAN interface; skipping ufw exit-node route rule"
  fi
fi

# 6. Best-effort hardening (non-fatal if the packages aren't available).
if command -v apt-get >/dev/null 2>&1; then
  log "Installing hardening packages (fail2ban, unattended-upgrades)..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq || warn "apt-get update failed; skipping hardening packages"
  apt-get install -y -qq fail2ban unattended-upgrades \
    || warn "could not install hardening packages"
fi

echo -e "${GREEN}==> Setup Complete!${NC}"
echo ""
echo "Next steps:"
echo "  1. Approve the exit node in the Tailscale admin console:"
echo "     https://login.tailscale.com/admin/machines"
echo "     (open '$TS_HOSTNAME' -> Edit route settings -> Use as exit node)"
echo "  2. From another tailnet device:"
echo "       sudo tailscale set --exit-node=$TS_HOSTNAME"
echo "       curl -s https://api.ipify.org ; echo   # should show your home IP"
echo "  3. Disable key expiry for this node in the admin console:"
echo "     https://login.tailscale.com/admin/machines"
echo "     (open '$TS_HOSTNAME' -> ... -> Disable key expiry)"
echo "     Tailscale enforces a fail-close policy on key expiry: once the"
echo "     node key expires, its advertised exit-node route goes dark for"
echo "     every device using it. There's no CLI flag for this -- it's a"
echo "     per-device admin console setting -- so it has to be done by hand."
