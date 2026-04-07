#!/usr/bin/env bash
set -euo pipefail

BOOTSTRAP_ENV="/etc/tailpi/bootstrap.env"

if [[ -f "$BOOTSTRAP_ENV" ]]; then
  # shellcheck disable=SC1090
  source "$BOOTSTRAP_ENV"
fi

: "${ENABLE_NFTABLES:=1}"
: "${ENABLE_IPV6_FORWARDING:=0}"
: "${LAN_INTERFACE:=}"
: "${TS_INTERFACE:=tailscale0}"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

pass() {
  printf '[pass] %s\n' "$*"
  PASS_COUNT=$((PASS_COUNT + 1))
}

warn() {
  printf '[warn] %s\n' "$*"
  WARN_COUNT=$((WARN_COUNT + 1))
}

fail() {
  printf '[fail] %s\n' "$*"
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

check_tailscaled() {
  if systemctl is-active --quiet tailscaled; then
    pass "tailscaled is active"
  else
    fail "tailscaled is not active"
  fi
}

check_forwarding() {
  local ipv4_value
  local ipv6_value

  ipv4_value="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || printf '0')"
  if [[ "$ipv4_value" == "1" ]]; then
    pass "IPv4 forwarding is enabled"
  else
    fail "IPv4 forwarding is disabled"
  fi

  ipv6_value="$(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null || printf '0')"
  if [[ "$ENABLE_IPV6_FORWARDING" == "1" ]]; then
    if [[ "$ipv6_value" == "1" ]]; then
      pass "IPv6 forwarding is enabled"
    else
      fail "IPv6 forwarding is expected but disabled"
    fi
  else
    if [[ "$ipv6_value" == "0" ]]; then
      pass "IPv6 forwarding remains disabled by config"
    else
      warn "IPv6 forwarding is enabled even though tailpi config leaves it off"
    fi
  fi
}

check_tailscale_interface() {
  local backend_state=""

  if command -v tailscale >/dev/null 2>&1; then
    backend_state="$(tailscale status --json 2>/dev/null | jq -r '.BackendState // empty' 2>/dev/null || true)"
  fi

  if ip link show "$TS_INTERFACE" >/dev/null 2>&1; then
    pass "Tailscale interface ${TS_INTERFACE} exists"
    return
  fi

  case "$backend_state" in
    Running|NeedsMachineAuth)
      fail "Tailscale backend is ${backend_state} but ${TS_INTERFACE} is missing"
      ;;
    *)
      warn "Tailscale interface ${TS_INTERFACE} is not present yet (backend state: ${backend_state:-unknown})"
      ;;
  esac
}

check_nftables() {
  if [[ "$ENABLE_NFTABLES" != "1" ]]; then
    warn "nftables checks skipped because ENABLE_NFTABLES=0"
    return
  fi

  if systemctl is-active --quiet nftables; then
    pass "nftables service is active"
  else
    fail "nftables service is not active"
  fi

  if nft list table inet tailpi_exit >/dev/null 2>&1; then
    pass "tailpi forward table is loaded"
  else
    fail "inet tailpi_exit table is missing"
  fi

  if nft list table ip tailpi_exit_nat >/dev/null 2>&1; then
    pass "tailpi NAT table is loaded"
  else
    fail "ip tailpi_exit_nat table is missing"
  fi

  if [[ -n "$LAN_INTERFACE" ]]; then
    if nft list chain inet tailpi_exit forward 2>/dev/null | grep -F "iifname \"${TS_INTERFACE}\" oifname \"${LAN_INTERFACE}\" accept" >/dev/null; then
      pass "forward rule for ${TS_INTERFACE} -> ${LAN_INTERFACE} exists"
    else
      fail "forward rule for ${TS_INTERFACE} -> ${LAN_INTERFACE} is missing"
    fi

    if nft list chain ip tailpi_exit_nat postrouting 2>/dev/null | grep -F "oifname \"${LAN_INTERFACE}\" ip saddr 100.64.0.0/10 masquerade" >/dev/null; then
      pass "masquerade rule for ${LAN_INTERFACE} exists"
    else
      fail "masquerade rule for ${LAN_INTERFACE} is missing"
    fi
  else
    warn "LAN_INTERFACE is unknown; forward/NAT rule validation is partial"
  fi
}

print_tailscale_ips() {
  local ips

  if ! command -v tailscale >/dev/null 2>&1; then
    warn "tailscale CLI is not installed"
    return
  fi

  ips="$(tailscale ip 2>/dev/null || true)"
  if [[ -n "$ips" ]]; then
    pass "tailscale IPs: ${ips//$'\n'/, }"
  else
    warn "tailscale IPs are not available yet"
  fi
}

print_summary() {
  printf '\nSummary: %s pass, %s warn, %s fail\n' "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT"

  if [[ "$FAIL_COUNT" -gt 0 ]]; then
    exit 1
  fi
}

main() {
  check_tailscaled
  check_forwarding
  check_tailscale_interface
  check_nftables
  print_tailscale_ips
  print_summary
}

main "$@"
