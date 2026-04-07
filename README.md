# tailpi

`tailpi` prepares a Debian or Raspberry Pi OS host to act as a Tailscale exit node with a small, rerunnable `bootstrap.sh`.

The goal is simple host prep:

- install the baseline packages you actually need
- install and start Tailscale
- enable forwarding
- install a minimal nftables ruleset for Tailscale forwarding and IPv4 masquerade
- drop a conservative SSH hardening snippet
- leave Tailscale identity and role changes explicit and visible to the operator

## What it does

After `sudo ./bootstrap.sh` on the target Pi, the repo will:

- create managed directories under `/opt/tailpi`, `/etc/tailpi`, `/var/lib/tailpi`, and `/var/log/tailpi`
- install baseline packages such as `curl`, `jq`, `nftables`, `openssh-server`, and optionally `avahi-daemon`
- install Tailscale with the official Linux install script if it is missing
- enable and start `tailscaled`
- install `/etc/ssh/sshd_config.d/60-tailpi-hardening.conf` and validate with `sshd -t`
- install `/etc/sysctl.d/60-tailpi-forwarding.conf` and apply it safely
- install `/etc/nftables.d/tailpi-exit-node.nft`
- ensure `/etc/nftables.conf` includes the tailpi rules without replacing unrelated config
- inspect `tailscale status --json`
- write effective runtime settings to `/etc/tailpi/bootstrap.env`
- install `/opt/tailpi/bin/tailpi-exit-check`
- install an optional on-demand systemd unit at `/etc/systemd/system/tailpi-check.service`
- print a short summary and the exact manual follow-up that is still needed

## What it does not do

This repo does not manage:

- first-boot imaging
- Wi-Fi setup
- initial hostname changes
- initial SSH key injection
- Tailscale ACL or policy changes in the admin console
- router or upstream firewall policy outside the host itself

## Repo Layout

```text
.
├── bootstrap.sh
├── config.env
├── files
│   ├── nftables
│   │   └── tailpi-exit-node.nft.tmpl
│   ├── ssh
│   │   └── 60-tailpi-hardening.conf
│   ├── systemd
│   │   └── tailpi-check.service.tmpl
│   └── sysctl
│       └── 60-tailpi-forwarding.conf.tmpl
├── README.md
└── scripts
    └── tailpi-exit-check.sh
```

## File Roles

- `bootstrap.sh`: main operator entrypoint
- `config.env`: small set of operator-tunable defaults
- `files/ssh/60-tailpi-hardening.conf`: conservative SSH hardening drop-in
- `files/sysctl/60-tailpi-forwarding.conf.tmpl`: persistent forwarding config
- `files/nftables/tailpi-exit-node.nft.tmpl`: additive nftables rules for exit-node traffic
- `files/systemd/tailpi-check.service.tmpl`: optional oneshot wrapper for the readiness helper
- `scripts/tailpi-exit-check.sh`: lightweight readiness check installed under `/opt/tailpi/bin`

## Managed Host Paths

Bootstrap manages these host-side paths:

- `/opt/tailpi`
- `/opt/tailpi/bin/tailpi-exit-check`
- `/etc/tailpi/bootstrap.env`
- `/etc/ssh/sshd_config.d/60-tailpi-hardening.conf`
- `/etc/sysctl.d/60-tailpi-forwarding.conf`
- `/etc/nftables.d/tailpi-exit-node.nft`
- `/etc/systemd/system/tailpi-check.service`
- `/var/lib/tailpi`
- `/var/log/tailpi`

If Tailscale inspection succeeds, `bootstrap.sh` also writes JSON snapshots into `/var/lib/tailpi/`.

## Defaults

The default `config.env` is intentionally small:

```bash
INSTALL_TAILSCALE="1"
ENABLE_TAILSCALE_SSH="0"
INSTALL_AVAHI="1"
ENABLE_IPV6_FORWARDING="0"
ENABLE_NFTABLES="1"
LAN_INTERFACE=""
TS_INTERFACE="tailscale0"
ADVERTISE_EXIT_NODE="0"
ADVERTISE_LAN_SUBNETS="0"
LAN_SUBNET_ROUTES=""
TAILPI_ROOT="/opt/tailpi"
TAILPI_ETC="/etc/tailpi"
TAILPI_STATE="/var/lib/tailpi"
TAILPI_LOG="/var/log/tailpi"
```

Notes:

- `LAN_INTERFACE=""` means `bootstrap.sh` will try to detect the primary egress interface from the default route.
- `ENABLE_IPV6_FORWARDING="0"` keeps IPv6 forwarding off by default.
- `ADVERTISE_EXIT_NODE="0"` and `ADVERTISE_LAN_SUBNETS="0"` mean tailpi prepares the host but does not change the node role by default.

## Bootstrap Behavior

`bootstrap.sh` is written to be boring and rerunnable:

1. verify it is running as root
2. load `config.env`
3. detect the primary egress interface when needed
4. run `apt-get update`
5. install a lean package set
6. install Tailscale if missing
7. enable and start `tailscaled`
8. create managed directories
9. install the helper script and optional check unit
10. install the SSH snippet and validate with `sshd -t`
11. install sysctl forwarding config and apply it
12. install and load the nftables rules when enabled
13. inspect `tailscale status --json`
14. print manual follow-up commands instead of forcing risky Tailscale role changes

Where practical, managed files are only replaced when their contents change.

## Tailscale Behavior

Tailpi separates two things:

- host preparation
- mutating Tailscale node settings

Host preparation is automated. Tailscale identity and role changes stay explicit.

Examples:

- if the node is not logged in yet, bootstrap prints `sudo tailscale up`
- if `ENABLE_TAILSCALE_SSH="1"` and Tailscale SSH is not enabled, bootstrap prints `sudo tailscale set --ssh`
- if `ADVERTISE_EXIT_NODE="1"`, bootstrap prints `sudo tailscale set --advertise-exit-node=true`
- if `ADVERTISE_LAN_SUBNETS="1"`, bootstrap prints `sudo tailscale set --advertise-routes=...`

If you intentionally want a single first-login command instead of the split follow-up, the usual pattern is:

```bash
sudo tailscale up --advertise-exit-node
```

Or, if you are already logged in:

```bash
sudo tailscale set --advertise-exit-node=true
```

If the node is not yet logged in, the script keeps the follow-up split into:

- log in first with `sudo tailscale up`
- then apply the requested node settings with `sudo tailscale set ...`

This keeps the role change visible and easy to verify.

## Exit-Node And Firewall Behavior

The firewall implementation is nftables-first and intentionally narrow.

Tailpi installs:

- an `inet` table named `tailpi_exit` with forward-chain rules for Tailscale traffic
- an `ip` table named `tailpi_exit_nat` with IPv4 masquerade for `100.64.0.0/10` traffic leaving the primary egress interface

Important details:

- it only manages its own tables
- it does not try to become a complete host firewall policy
- it appends an include to `/etc/nftables.conf` if needed instead of replacing unrelated firewall config
- it enables IPv4 forwarding persistently
- it leaves IPv6 forwarding off unless you explicitly enable it

`LAN_INTERFACE` matters because the NAT rule needs a real outbound interface. If auto-detection is wrong for your Pi, set it explicitly in `config.env` and rerun bootstrap.

Subnet route advertisement is optional. The forwarding rules are already suitable for later `--advertise-routes=...` use, but route advertisement itself remains a Tailscale-side action.

## Usage

Clone the repo onto the Pi, adjust `config.env` if needed, and run:

```bash
sudo ./bootstrap.sh
```

Then review the summary output and run the exact follow-up commands it prints.

You can also run the readiness helper directly:

```bash
sudo /opt/tailpi/bin/tailpi-exit-check
```

Or through systemd:

```bash
sudo systemctl start tailpi-check.service
sudo journalctl -u tailpi-check.service -n 50 --no-pager
```

## Manual Follow-Up States

Typical states after bootstrap:

- not logged in: run `sudo tailscale up`
- logged in, SSH wanted: run `sudo tailscale set --ssh`
- logged in, exit-node wanted: run `sudo tailscale set --advertise-exit-node=true`
- logged in, subnet routes wanted: run `sudo tailscale set --advertise-routes=192.168.1.0/24`
- admin approval still needed: approve the node in the Tailscale admin console

If you want a one-shot example after login:

```bash
sudo tailscale set --ssh --advertise-exit-node=true --advertise-routes=192.168.1.0/24
```

Adjust the flags to match your `config.env`.

## Safety Notes

- The SSH hardening snippet disables password and keyboard-interactive authentication. Make sure key-based access already works before you close your current session.
- Exit-node traffic means other devices may route internet-bound traffic through this Pi. Review the security and privacy implications before advertising it as an exit node.
- Forwarding and nftables changes affect live networking. Keep your current session open while validating.
- If you already maintain a broader nftables policy, review `/etc/nftables.conf` after bootstrap so you understand where the tailpi include sits.
