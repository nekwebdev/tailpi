#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/config.env"
SSH_SNIPPET_SOURCE="${SCRIPT_DIR}/files/ssh/60-tailpi-hardening.conf"
SYSCTL_TEMPLATE="${SCRIPT_DIR}/files/sysctl/60-tailpi-forwarding.conf.tmpl"
NFT_TEMPLATE="${SCRIPT_DIR}/files/nftables/tailpi-exit-node.nft.tmpl"
CHECK_SCRIPT_SOURCE="${SCRIPT_DIR}/scripts/tailpi-exit-check.sh"
CHECK_SERVICE_TEMPLATE="${SCRIPT_DIR}/files/systemd/tailpi-check.service.tmpl"

TAILPI_ROOT=""
TAILPI_ETC=""
TAILPI_STATE=""
TAILPI_LOG=""
LAN_INTERFACE=""
EFFECTIVE_LAN_INTERFACE=""
TS_INTERFACE=""
INSTALL_TAILSCALE=""
ENABLE_TAILSCALE_SSH=""
INSTALL_AVAHI=""
ENABLE_IPV6_FORWARDING=""
ENABLE_NFTABLES=""
ADVERTISE_EXIT_NODE=""
ADVERTISE_LAN_SUBNETS=""
LAN_SUBNET_ROUTES=""

SSH_SNIPPET_DEST="/etc/ssh/sshd_config.d/60-tailpi-hardening.conf"
SYSCTL_DEST="/etc/sysctl.d/60-tailpi-forwarding.conf"
NFT_DEST="/etc/nftables.d/tailpi-exit-node.nft"
NFT_MAIN_CONF="/etc/nftables.conf"
CHECK_SCRIPT_DEST=""
CHECK_SERVICE_DEST="/etc/systemd/system/tailpi-check.service"
BOOTSTRAP_STATE_DEST=""

TAILSCALE_STATUS_JSON=""
TAILSCALE_PREFS_JSON=""
TAILSCALE_BACKEND_STATE=""
TAILSCALE_SELF_NAME=""
TAILSCALE_SSH_ENABLED=""
TAILSCALE_EXIT_NODE_ENABLED=""
TAILSCALE_SUBNET_ROUTES=""

SUMMARY_CHANGED=()
SUMMARY_STATUS=()
SUMMARY_MANUAL=()
SSH_SNIPPET_CHANGED=0

log() {
  printf '[tailpi] %s\n' "$*"
}

warn() {
  printf '[tailpi] warning: %s\n' "$*" >&2
}

fatal() {
  printf '[tailpi] error: %s\n' "$*" >&2
  exit 1
}

append_unique() {
  local item="$1"
  local existing

  for existing in "${SUMMARY_MANUAL[@]}"; do
    if [[ "$existing" == "$item" ]]; then
      return
    fi
  done

  SUMMARY_MANUAL+=("$item")
}

add_status() {
  SUMMARY_STATUS+=("$1")
}

add_change() {
  SUMMARY_CHANGED+=("$1")
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    fatal "run bootstrap as root: sudo ./bootstrap.sh"
  fi
}

set_defaults() {
  : "${INSTALL_TAILSCALE:=1}"
  : "${ENABLE_TAILSCALE_SSH:=0}"
  : "${INSTALL_AVAHI:=1}"
  : "${ENABLE_IPV6_FORWARDING:=0}"
  : "${ENABLE_NFTABLES:=1}"
  : "${LAN_INTERFACE:=}"
  : "${TS_INTERFACE:=tailscale0}"
  : "${ADVERTISE_EXIT_NODE:=0}"
  : "${ADVERTISE_LAN_SUBNETS:=0}"
  : "${LAN_SUBNET_ROUTES:=}"
  : "${TAILPI_ROOT:=/opt/tailpi}"
  : "${TAILPI_ETC:=/etc/tailpi}"
  : "${TAILPI_STATE:=/var/lib/tailpi}"
  : "${TAILPI_LOG:=/var/log/tailpi}"

  CHECK_SCRIPT_DEST="${TAILPI_ROOT}/bin/tailpi-exit-check"
  BOOTSTRAP_STATE_DEST="${TAILPI_ETC}/bootstrap.env"
}

require_bool() {
  local name="$1"
  local value="${!name:-}"

  case "$value" in
    0|1) ;;
    *) fatal "${name} must be \"0\" or \"1\" (got: ${value:-unset})" ;;
  esac
}

validate_config() {
  require_bool "INSTALL_TAILSCALE"
  require_bool "ENABLE_TAILSCALE_SSH"
  require_bool "INSTALL_AVAHI"
  require_bool "ENABLE_IPV6_FORWARDING"
  require_bool "ENABLE_NFTABLES"
  require_bool "ADVERTISE_EXIT_NODE"
  require_bool "ADVERTISE_LAN_SUBNETS"

  if [[ -z "$TS_INTERFACE" ]]; then
    fatal "TS_INTERFACE must not be empty"
  fi

  if [[ "$ADVERTISE_LAN_SUBNETS" == "1" && -z "${LAN_SUBNET_ROUTES//[[:space:]]/}" ]]; then
    fatal "LAN_SUBNET_ROUTES must be set when ADVERTISE_LAN_SUBNETS=1"
  fi
}

load_config() {
  if [[ ! -f "$CONFIG_FILE" ]]; then
    fatal "missing config file: ${CONFIG_FILE}"
  fi

  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  set_defaults
  validate_config
}

resolve_lan_interface() {
  if [[ -n "$LAN_INTERFACE" ]]; then
    EFFECTIVE_LAN_INTERFACE="$LAN_INTERFACE"
  else
    EFFECTIVE_LAN_INTERFACE="$(ip -4 route list default 2>/dev/null | awk 'NR==1 {print $5}')"
  fi

  if [[ -z "$EFFECTIVE_LAN_INTERFACE" ]]; then
    EFFECTIVE_LAN_INTERFACE="$(ip route show default 2>/dev/null | awk 'NR==1 {print $5}')"
  fi

  if [[ "$ENABLE_NFTABLES" == "1" && -z "$EFFECTIVE_LAN_INTERFACE" ]]; then
    fatal "could not detect the primary egress interface; set LAN_INTERFACE in config.env"
  fi

  if [[ -n "$EFFECTIVE_LAN_INTERFACE" ]] && ! ip link show "$EFFECTIVE_LAN_INTERFACE" >/dev/null 2>&1; then
    fatal "configured LAN interface does not exist: ${EFFECTIVE_LAN_INTERFACE}"
  fi

  if [[ "$EFFECTIVE_LAN_INTERFACE" == "$TS_INTERFACE" ]]; then
    fatal "LAN interface and Tailscale interface must differ"
  fi

  if [[ -n "$EFFECTIVE_LAN_INTERFACE" ]]; then
    add_status "primary egress interface: ${EFFECTIVE_LAN_INTERFACE}"
  fi
}

run_apt_update() {
  log "running apt-get update"
  apt-get update
}

install_baseline_packages() {
  local packages=(
    git
    curl
    vim
    htop
    jq
    ca-certificates
    rsync
    openssh-server
    nftables
  )

  if [[ "$INSTALL_AVAHI" == "1" ]]; then
    packages+=(avahi-daemon)
  fi

  log "installing baseline packages"
  DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
  add_status "baseline packages present"
}

install_tailscale_if_needed() {
  if command -v tailscale >/dev/null 2>&1; then
    add_status "tailscale CLI already installed"
    return
  fi

  if [[ "$INSTALL_TAILSCALE" != "1" ]]; then
    fatal "tailscale is missing and INSTALL_TAILSCALE=0; install it manually or enable INSTALL_TAILSCALE"
  fi

  log "installing tailscale via the official install script"
  curl -fsSL https://tailscale.com/install.sh | sh
  add_change "installed Tailscale"
}

ensure_service_running() {
  local unit="$1"
  local label="$2"
  local was_enabled=0
  local was_active=0

  if ! systemctl list-unit-files "$unit" >/dev/null 2>&1; then
    fatal "expected systemd unit not found: ${unit}"
  fi

  if systemctl is-enabled --quiet "$unit"; then
    was_enabled=1
  fi

  if systemctl is-active --quiet "$unit"; then
    was_active=1
  fi

  systemctl enable --now "$unit" >/dev/null

  if [[ "$was_enabled" == "0" || "$was_active" == "0" ]]; then
    add_change "${label} enabled and running"
  else
    add_status "${label} already enabled and running"
  fi
}

ensure_managed_directories() {
  local dir

  for dir in \
    "$TAILPI_ROOT" \
    "$TAILPI_ROOT/bin" \
    "$TAILPI_ETC" \
    "$TAILPI_STATE" \
    "$TAILPI_LOG"
  do
    if [[ ! -d "$dir" ]]; then
      install -d -m 0755 "$dir"
      add_change "created directory ${dir}"
    fi
  done
}

install_file_if_changed() {
  local source_file="$1"
  local dest_file="$2"
  local mode="$3"
  local label="$4"
  local changed=0

  if [[ -f "$dest_file" ]] && cmp -s "$source_file" "$dest_file"; then
    add_status "${label} already current"
  else
    install -D -m "$mode" "$source_file" "$dest_file"
    add_change "${label} updated"
    changed=1
  fi

  if [[ "$changed" == "1" ]]; then
    return 0
  fi

  return 1
}

render_template() {
  local template_file="$1"
  local rendered_file="$2"

  sed \
    -e "s/__LAN_INTERFACE__/${EFFECTIVE_LAN_INTERFACE}/g" \
    -e "s/__TS_INTERFACE__/${TS_INTERFACE}/g" \
    -e "s/__ENABLE_IPV6_FORWARDING__/${ENABLE_IPV6_FORWARDING}/g" \
    "$template_file" >"$rendered_file"
}

install_ssh_hardening() {
  log "installing SSH hardening snippet"

  if install_file_if_changed "$SSH_SNIPPET_SOURCE" "$SSH_SNIPPET_DEST" 0644 "SSH hardening snippet"; then
    SSH_SNIPPET_CHANGED=1
  fi

  sshd -t
  add_status "sshd configuration validates cleanly"

  if [[ "$SSH_SNIPPET_CHANGED" == "1" ]]; then
    if systemctl list-unit-files ssh.service >/dev/null 2>&1; then
      systemctl reload ssh
    elif systemctl list-unit-files sshd.service >/dev/null 2>&1; then
      systemctl reload sshd
    fi

    add_change "reloaded SSH service after snippet update"
  fi

  append_unique "verify the current SSH session still works before you disconnect"
}

apply_sysctl_config() {
  local tmp_file

  tmp_file="$(mktemp)"
  render_template "$SYSCTL_TEMPLATE" "$tmp_file"
  install_file_if_changed "$tmp_file" "$SYSCTL_DEST" 0644 "sysctl forwarding config" || true
  rm -f "$tmp_file"

  sysctl -q -p "$SYSCTL_DEST"
  add_status "kernel forwarding values applied"
}

ensure_nftables_include() {
  local include_line='include "/etc/nftables.d/tailpi-exit-node.nft"'

  install -d -m 0755 /etc/nftables.d

  if [[ ! -f "$NFT_MAIN_CONF" ]]; then
    printf '%s\n%s\n%s\n%s\n' '#!/usr/sbin/nft -f' '' 'flush ruleset' 'include "/etc/nftables.d/*.nft"' >"$NFT_MAIN_CONF"
    chmod 0644 "$NFT_MAIN_CONF"
    add_change "created ${NFT_MAIN_CONF} with /etc/nftables.d include"
    return
  fi

  if grep -Fqx "$include_line" "$NFT_MAIN_CONF" || grep -Fqx 'include "/etc/nftables.d/*.nft"' "$NFT_MAIN_CONF"; then
    add_status "${NFT_MAIN_CONF} already includes tailpi rules"
    return
  fi

  printf '\n%s\n' "$include_line" >>"$NFT_MAIN_CONF"
  add_change "appended tailpi nftables include to ${NFT_MAIN_CONF}"
}

apply_nftables_config() {
  local tmp_file

  if [[ "$ENABLE_NFTABLES" != "1" ]]; then
    add_status "nftables support disabled by config"
    return
  fi

  log "installing nftables rules"
  tmp_file="$(mktemp)"
  render_template "$NFT_TEMPLATE" "$tmp_file"
  install_file_if_changed "$tmp_file" "$NFT_DEST" 0644 "nftables exit-node rules" || true
  rm -f "$tmp_file"

  ensure_nftables_include

  if nft list table inet tailpi_exit >/dev/null 2>&1; then
    nft delete table inet tailpi_exit
  fi

  if nft list table ip tailpi_exit_nat >/dev/null 2>&1; then
    nft delete table ip tailpi_exit_nat
  fi

  nft -f "$NFT_DEST"
  add_status "tailpi nftables tables loaded"
  ensure_service_running nftables.service "nftables"
}

install_helper_script() {
  log "installing exit-node readiness helper"
  install_file_if_changed "$CHECK_SCRIPT_SOURCE" "$CHECK_SCRIPT_DEST" 0755 "exit-node helper script" || true
}

install_check_service() {
  local tmp_file

  tmp_file="$(mktemp)"
  sed \
    -e "s#__CHECK_SCRIPT__#${CHECK_SCRIPT_DEST}#g" \
    "$CHECK_SERVICE_TEMPLATE" >"$tmp_file"

  if install_file_if_changed "$tmp_file" "$CHECK_SERVICE_DEST" 0644 "tailpi-check systemd unit"; then
    systemctl daemon-reload
    add_change "reloaded systemd after tailpi-check unit update"
  fi

  rm -f "$tmp_file"
  add_status "tailpi-check.service installed but not enabled"
}

write_bootstrap_state() {
  local tmp_file

  tmp_file="$(mktemp)"
  cat >"$tmp_file" <<EOF
INSTALL_TAILSCALE="${INSTALL_TAILSCALE}"
ENABLE_TAILSCALE_SSH="${ENABLE_TAILSCALE_SSH}"
INSTALL_AVAHI="${INSTALL_AVAHI}"
ENABLE_IPV6_FORWARDING="${ENABLE_IPV6_FORWARDING}"
ENABLE_NFTABLES="${ENABLE_NFTABLES}"
LAN_INTERFACE="${EFFECTIVE_LAN_INTERFACE}"
TS_INTERFACE="${TS_INTERFACE}"
ADVERTISE_EXIT_NODE="${ADVERTISE_EXIT_NODE}"
ADVERTISE_LAN_SUBNETS="${ADVERTISE_LAN_SUBNETS}"
LAN_SUBNET_ROUTES="${LAN_SUBNET_ROUTES}"
TAILPI_ROOT="${TAILPI_ROOT}"
TAILPI_ETC="${TAILPI_ETC}"
TAILPI_STATE="${TAILPI_STATE}"
TAILPI_LOG="${TAILPI_LOG}"
SSH_SNIPPET_DEST="${SSH_SNIPPET_DEST}"
SYSCTL_DEST="${SYSCTL_DEST}"
NFT_DEST="${NFT_DEST}"
CHECK_SCRIPT_DEST="${CHECK_SCRIPT_DEST}"
CHECK_SERVICE_DEST="${CHECK_SERVICE_DEST}"
EOF

  install_file_if_changed "$tmp_file" "$BOOTSTRAP_STATE_DEST" 0644 "tailpi bootstrap state" || true
  rm -f "$tmp_file"
}

normalize_csv() {
  local value="$1"

  if [[ -z "$value" ]]; then
    return
  fi

  printf '%s\n' "$value" \
    | tr ',' '\n' \
    | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
    | sed '/^$/d' \
    | sort \
    | paste -sd, -
}

collect_tailscale_state() {
  local prefs_file
  local status_file

  if ! command -v tailscale >/dev/null 2>&1; then
    warn "tailscale CLI is not available for inspection"
    append_unique "install Tailscale and rerun bootstrap to inspect node state"
    return
  fi

  status_file="${TAILPI_STATE}/tailscale-status.json"
  if TAILSCALE_STATUS_JSON="$(tailscale status --json 2>/dev/null)"; then
    printf '%s\n' "$TAILSCALE_STATUS_JSON" >"$status_file"
    TAILSCALE_BACKEND_STATE="$(printf '%s\n' "$TAILSCALE_STATUS_JSON" | jq -r '.BackendState // empty')"
    TAILSCALE_SELF_NAME="$(printf '%s\n' "$TAILSCALE_STATUS_JSON" | jq -r '.Self.DNSName // empty')"
    add_status "tailscale backend state: ${TAILSCALE_BACKEND_STATE:-unknown}"
  else
    warn "tailscale status inspection failed"
    append_unique "inspect Tailscale manually: sudo tailscale status --json | jq"
  fi

  prefs_file="${TAILPI_STATE}/tailscale-prefs.json"
  if TAILSCALE_PREFS_JSON="$(tailscale debug prefs --json 2>/dev/null)"; then
    printf '%s\n' "$TAILSCALE_PREFS_JSON" >"$prefs_file"
    TAILSCALE_SSH_ENABLED="$(printf '%s\n' "$TAILSCALE_PREFS_JSON" | jq -r '.RunSSH // empty')"
    TAILSCALE_EXIT_NODE_ENABLED="$(printf '%s\n' "$TAILSCALE_PREFS_JSON" | jq -r 'if has("AdvertiseExitNode") and .AdvertiseExitNode != null then (.AdvertiseExitNode | tostring) else (((((.AdvertiseRoutes // []) | index("0.0.0.0/0")) != null) or (((.AdvertiseRoutes // []) | index("::/0")) != null)) | tostring) end')"
    TAILSCALE_SUBNET_ROUTES="$(printf '%s\n' "$TAILSCALE_PREFS_JSON" | jq -r '(.AdvertiseRoutes // []) | map(select(. != "0.0.0.0/0" and . != "::/0")) | join(",")')"
  else
    warn "tailscale debug prefs inspection is unavailable; follow-up output will stay conservative"
  fi
}

build_manual_followup() {
  local desired_routes=""
  local current_routes=""

  desired_routes="$(normalize_csv "$LAN_SUBNET_ROUTES")"
  current_routes="$(normalize_csv "$TAILSCALE_SUBNET_ROUTES")"

  if [[ -z "$TAILSCALE_BACKEND_STATE" ]]; then
    append_unique "inspect Tailscale state manually: sudo tailscale status --json | jq"
    return
  fi

  case "$TAILSCALE_BACKEND_STATE" in
    Running|NeedsMachineAuth)
      ;;
    NeedsLogin|NoState|Stopped)
      append_unique "log in to Tailscale: sudo tailscale up"

      if [[ "$ENABLE_TAILSCALE_SSH" == "1" ]]; then
        append_unique "after login, enable Tailscale SSH if desired: sudo tailscale set --ssh"
      fi

      if [[ "$ADVERTISE_EXIT_NODE" == "1" && "$ADVERTISE_LAN_SUBNETS" == "1" ]]; then
        append_unique "after login, advertise exit-node and subnet routes: sudo tailscale set --advertise-exit-node=true --advertise-routes=${desired_routes}"
      elif [[ "$ADVERTISE_EXIT_NODE" == "1" ]]; then
        append_unique "after login, advertise exit-node mode: sudo tailscale set --advertise-exit-node=true"
      elif [[ "$ADVERTISE_LAN_SUBNETS" == "1" ]]; then
        append_unique "after login, advertise LAN subnet routes: sudo tailscale set --advertise-routes=${desired_routes}"
      fi

      return
      ;;
    Starting)
      append_unique "tailscaled is still starting; rerun: sudo tailscale status --json | jq"
      return
      ;;
    *)
      append_unique "inspect Tailscale backend state manually: sudo tailscale status --json | jq"
      return
      ;;
  esac

  if [[ "$TAILSCALE_BACKEND_STATE" == "NeedsMachineAuth" ]]; then
    append_unique "approve this node in the Tailscale admin console"
  fi

  if [[ "$ENABLE_TAILSCALE_SSH" == "1" && "$TAILSCALE_SSH_ENABLED" != "true" ]]; then
    append_unique "enable Tailscale SSH if desired: sudo tailscale set --ssh"
  fi

  if [[ "$ADVERTISE_EXIT_NODE" == "1" && "$TAILSCALE_EXIT_NODE_ENABLED" != "true" ]]; then
    if [[ "$ADVERTISE_LAN_SUBNETS" == "1" ]]; then
      append_unique "advertise exit-node and subnet routes: sudo tailscale set --advertise-exit-node=true --advertise-routes=${desired_routes}"
    else
      append_unique "advertise exit-node mode: sudo tailscale set --advertise-exit-node=true"
    fi
  fi

  if [[ "$ADVERTISE_LAN_SUBNETS" == "1" && "$desired_routes" != "$current_routes" ]]; then
    if [[ "$ADVERTISE_EXIT_NODE" == "1" && "$TAILSCALE_EXIT_NODE_ENABLED" != "true" ]]; then
      :
    else
      append_unique "advertise LAN subnet routes: sudo tailscale set --advertise-routes=${desired_routes}"
    fi
  fi

  if [[ -n "$TAILSCALE_SELF_NAME" ]]; then
    add_status "tailscale node identity: ${TAILSCALE_SELF_NAME}"
  fi
}

enable_avahi_if_requested() {
  if [[ "$INSTALL_AVAHI" != "1" ]]; then
    add_status "avahi installation disabled by config"
    return
  fi

  ensure_service_running avahi-daemon.service "avahi-daemon"
}

print_summary() {
  local item

  printf '\n== tailpi summary ==\n'

  if [[ "${#SUMMARY_CHANGED[@]}" -gt 0 ]]; then
    printf '\nchanges:\n'
    for item in "${SUMMARY_CHANGED[@]}"; do
      printf '  - %s\n' "$item"
    done
  fi

  if [[ "${#SUMMARY_STATUS[@]}" -gt 0 ]]; then
    printf '\nstatus:\n'
    for item in "${SUMMARY_STATUS[@]}"; do
      printf '  - %s\n' "$item"
    done
  fi

  if [[ "${#SUMMARY_MANUAL[@]}" -gt 0 ]]; then
    printf '\nmanual follow-up:\n'
    for item in "${SUMMARY_MANUAL[@]}"; do
      printf '  - %s\n' "$item"
    done
  fi

  printf '\nmanaged paths:\n'
  printf '  - %s\n' "$TAILPI_ROOT"
  printf '  - %s\n' "$TAILPI_ETC"
  printf '  - %s\n' "$TAILPI_STATE"
  printf '  - %s\n' "$TAILPI_LOG"
}

main() {
  require_root
  load_config
  resolve_lan_interface

  run_apt_update
  install_baseline_packages
  install_tailscale_if_needed
  ensure_service_running tailscaled.service "tailscaled"
  ensure_managed_directories
  install_helper_script
  install_check_service
  install_ssh_hardening
  apply_sysctl_config
  apply_nftables_config
  write_bootstrap_state
  collect_tailscale_state
  build_manual_followup
  enable_avahi_if_requested
  print_summary
}

main "$@"
