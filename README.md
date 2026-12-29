# bare-metal-bootstrap

Public, secret-free automation for turning bare-metal machines into a running
homelab, from a fresh OS install to a host on the tailnet, **before** any
private, environment-specific configuration takes over.

Nothing in this repo is specific to one deployment or contains any secret.
Real host addresses and passwords live in your own private repo; the only
secrets any script reads are optional environment variables passed in at run time — `TS_AUTHKEY`
(Tailscale pre-auth key) and `CROWDSEC_ENROLL_KEY` — never committed, never
logged.

## Standalone bootstrap scripts

Single-purpose, secret-free installers for individual homelab roles — each is
self-contained and runs with a single anonymous `curl | bash`:

| Script | What it does | What it leaves for your private automation |
|---|---|---|
| [`bootstrap-ansible-controller.sh`](bootstrap-ansible-controller.sh) | Installs `ansible-core`, `python3`, `openssh-client`, `git`, the Doppler CLI, joins Tailscale, generates this host's SSH keypair, and (given `ANSIBLE_TARGETS`) pushes that key to each managed host | Galaxy collections, inventory, playbooks, secrets |
| [`bootstrap-nas-base.sh`](bootstrap-nas-base.sh) | Installs core apt/TLS packages + Docker, and joins Tailscale | Samba/NFS/Cockpit configuration, add-on containers |
| [`bootstrap-tailscale-exit-node.sh`](bootstrap-tailscale-exit-node.sh) | Installs Tailscale, enables IP forwarding, advertises the host as an exit node, tunes UDP GRO throughput, installs fail2ban + unattended-upgrades | Tailscale ACLs, DNS filtering config, monitoring |
| [`bootstrap-adguard-home.sh`](bootstrap-adguard-home.sh) | Installs AdGuard Home (DNS ad/tracker blocker) and starts it as a systemd service | All AdGuard config (upstream DNS, blocklists, admin password) — set through its own web wizard |
| [`bootstrap-exit-node-hardening.sh`](bootstrap-exit-node-hardening.sh) | Layers nftables tailnet-only port scoping + RFC1918 tunnel-ingress drop + CrowdSec (+ optional Suricata/Netdata) on an existing exit-node/AdGuard host | Tailscale ACLs (see [`tailscale-acl.example.hujson`](tailscale-acl.example.hujson)), fleet-specific port/CIDR tuning |

```bash
# Type/paste the key at the silent prompt rather than on the command line:
# `sudo TS_AUTHKEY=... bash` would put it in shell history and in sudo's own
# log line, which records command-line variable assignments.
read -rs TS_AUTHKEY && export TS_AUTHKEY
curl -fsSL https://raw.githubusercontent.com/thilagan-digital/bare-metal-bootstrap/main/<script>.sh \
  | sudo --preserve-env=TS_AUTHKEY bash
```

Omit `TS_AUTHKEY` for an interactive Tailscale login instead of a
non-interactive one. `bootstrap-exit-node-hardening.sh` takes its own set of
`HARDEN_*` flags — see its header comment.

## How downloads are verified

No script pipes a vendor's installer into a shell.

- **Tailscale, Doppler and CrowdSec** come from the vendor's signed apt
  repository. The signing key's fingerprint is pinned in the script, and the
  script stops if the downloaded key does not match. The package version is not
  pinned, so hosts keep getting security updates.
- **AdGuard Home** is a pinned release, checked against a SHA-256 in the script.
- Everything else comes from the distribution's own apt repositories.

The scripts themselves are fetched from this repo's `main` over HTTPS. To run a
reviewed version, put a commit SHA in place of `main` in the URL.

## Proxmox playbooks (removed)

The Proxmox VE cluster playbooks, `bootstrap-node.sh` and the operator CLI
playbook were removed in December 2026, when the cluster they built was being
retired. The last version is at
[`354afe7`](https://github.com/Thilagan-Digital/bare-metal-bootstrap/tree/354afe7).
It turns SSH host key checking off and answers host key prompts by itself, so
fix that before using it again.

## Why this repo is public

Every step here is generic and secret-free, so it can be fetched and run with
a single anonymous `curl | bash` — no GitHub PAT or deploy key. Anything that
needs a secret or is specific to one deployment (real inventory, vault, storage
topology) stays in your own private repo.

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md) for branch/commit conventions,
shell style, how to test changes locally, and the ground rules (no secrets,
no build-specific values, idempotent).

## License

[MIT](LICENSE)
