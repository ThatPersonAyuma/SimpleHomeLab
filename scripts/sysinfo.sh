#!/usr/bin/env bash
# scripts/sysinfo.sh — Host/kernel inspection. Safe without root.
# Usage: sysinfo.sh [--json] [--dry-run]
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
. "${SCRIPT_DIR}/../lib/common.sh"
load_env_file

JSON=false
DRY_RUN="${DRY_RUN:-false}"
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --json) JSON=true ;;
    --dry-run) DRY_RUN=true ;;
    -h|--help)
      echo "Usage: $0 [--json] [--dry-run]"
      exit 0
      ;;
    *) ARGS+=("$1") ;;
  esac
  shift
done
if [ "${#ARGS[@]}" -gt 0 ]; then set -- "${ARGS[@]}"; else set --; fi

num_or_zero() {
  case "$1" in
    ''|*[!0-9]*) printf '0' ;;
    *) printf '%s' "$1" ;;
  esac
}

svc_status() {
  local name="$1"
  if have systemctl; then
    if systemctl is-active --quiet "$name" 2>/dev/null; then
      printf 'active'
    elif [ -n "$(systemctl list-unit-files "${name}.service" --no-legend 2>/dev/null)" ]; then
      printf 'inactive'
    else
      printf 'unknown'
    fi
  else
    printf 'unknown'
  fi
}

hostname_v="$(hostname 2>/dev/null || printf 'unknown')"
kernel_v="$(uname -r 2>/dev/null || printf 'unknown')"
arch_v="$(uname -m 2>/dev/null || printf 'unknown')"
os_v="unknown"
if [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  os_v="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-unknown}")"
fi
cpu_cores="$(num_or_zero "$(nproc 2>/dev/null || printf 0)")"
load1="$(awk '{print $1}' /proc/loadavg 2>/dev/null || printf 0)"
load5="$(awk '{print $2}' /proc/loadavg 2>/dev/null || printf 0)"
load15="$(awk '{print $3}' /proc/loadavg 2>/dev/null || printf 0)"
uptime_s="$(awk '{print int($1)}' /proc/uptime 2>/dev/null || printf 0)"
uptime_s="$(num_or_zero "$uptime_s")"

mem_total=0; mem_used=0; mem_avail=0; swap_total=0; swap_used=0
if have free; then
  mem_total="$(free -m 2>/dev/null | awk '/^Mem:/{print $2; exit}')"
  mem_used="$(free -m 2>/dev/null | awk '/^Mem:/{print $3; exit}')"
  mem_avail="$(free -m 2>/dev/null | awk '/^Mem:/{print $7; exit}')"
  swap_total="$(free -m 2>/dev/null | awk '/^Swap:/{print $2; exit}')"
  swap_used="$(free -m 2>/dev/null | awk '/^Swap:/{print $3; exit}')"
fi
mem_total="$(num_or_zero "$mem_total")"
mem_used="$(num_or_zero "$mem_used")"
mem_avail="$(num_or_zero "$mem_avail")"
swap_total="$(num_or_zero "$swap_total")"
swap_used="$(num_or_zero "$swap_used")"
mem_pct=0
if [ "$mem_total" -gt 0 ]; then
  mem_pct=$(( mem_used * 100 / mem_total ))
fi

disk_total_mb=0; disk_used_mb=0; disk_avail_mb=0; disk_pct=0
if have df; then
  disk_total_mb="$(df -Pm / 2>/dev/null | awk 'NR==2{print $2}')"
  disk_used_mb="$(df -Pm / 2>/dev/null | awk 'NR==2{print $3}')"
  disk_avail_mb="$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}')"
  disk_pct="$(df -Pm / 2>/dev/null | awk 'NR==2{gsub("%","",$5); print $5}')"
fi
disk_total_mb="$(num_or_zero "$disk_total_mb")"
disk_used_mb="$(num_or_zero "$disk_used_mb")"
disk_avail_mb="$(num_or_zero "$disk_avail_mb")"
disk_pct="$(num_or_zero "$disk_pct")"
disk_total_gb=$(( disk_total_mb / 1024 ))
disk_used_gb=$(( disk_used_mb / 1024 ))
disk_free_gb=$(( disk_avail_mb / 1024 ))
disk_warn=false
if [ "$disk_pct" -ge "$DISK_WARN_PCT" ]; then disk_warn=true; fi

ssh_svc="$(svc_status ssh)"
if [ "$ssh_svc" = "unknown" ]; then ssh_svc="$(svc_status sshd)"; fi
tailscale_svc="$(svc_status tailscaled)"
caddy_svc="$(svc_status caddy)"
docker_svc="$(svc_status docker)"
ufw_svc="$(svc_status ufw)"

python_v="$(python3 --version 2>&1 | awk '{print $2; exit}' || printf 'unknown')"
case "$python_v" in ''|*[!0-9A-Za-z.+-]*) python_v="unknown" ;; esac
docker_v="unknown"
if have docker; then
  docker_v="$(docker version --format '{{.Server.Version}}' 2>/dev/null | awk 'NF{print $1; exit}' || true)"
  case "$docker_v" in ''|*[!0-9A-Za-z.+-]*) docker_v="unknown" ;; esac
fi

if [ "$JSON" = "true" ]; then
  printf '{"ok":true,"action":"sysinfo","target":"host","message":"ok","data":{'
  printf '"ts":"%s",' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '"hostname":"%s",' "$(json_escape "$hostname_v")"
  printf '"kernel":"%s",' "$(json_escape "$kernel_v")"
  printf '"os":"%s",' "$(json_escape "$os_v")"
  printf '"arch":"%s",' "$(json_escape "$arch_v")"
  printf '"cpu_cores":%s,' "$cpu_cores"
  printf '"load1":%s,"load5":%s,"load15":%s,' "$(num_or_zero "$load1")" "$(num_or_zero "$load5")" "$(num_or_zero "$load15")"
  printf '"uptime_seconds":%s,' "$uptime_s"
  printf '"mem_total_mb":%s,"mem_used_mb":%s,"mem_available_mb":%s,"mem_used_pct":%s,' \
    "$mem_total" "$mem_used" "$mem_avail" "$mem_pct"
  printf '"swap_total_mb":%s,"swap_used_mb":%s,' "$swap_total" "$swap_used"
  printf '"ram_budget_mb":%s,' "$(num_or_zero "$RAM_APP_BUDGET_MB")"
  printf '"disk_total_gb":%s,"disk_used_gb":%s,"disk_free_gb":%s,"disk_used_pct":%s,' \
    "$disk_total_gb" "$disk_used_gb" "$disk_free_gb" "$disk_pct"
  printf '"disk_warn_pct":%s,"disk_warn":%s,' "$(num_or_zero "$DISK_WARN_PCT")" "$disk_warn"
  printf '"python_version":"%s","docker_version":"%s",' "$(json_escape "$python_v")" "$(json_escape "$docker_v")"
  printf '"services":{"ssh":"%s","tailscaled":"%s","caddy":"%s","docker":"%s","ufw":"%s"}' \
    "$(json_escape "$ssh_svc")" "$(json_escape "$tailscale_svc")" \
    "$(json_escape "$caddy_svc")" "$(json_escape "$docker_svc")" "$(json_escape "$ufw_svc")"
  printf '}}\n'
  exit 0
fi

printf 'Host        : %s (%s, %s)\n' "$hostname_v" "$os_v" "$arch_v"
printf 'Kernel      : %s\n' "$kernel_v"
printf 'CPU / Load  : %s cores | %s %s %s\n' "$cpu_cores" "$load1" "$load5" "$load15"
printf 'Uptime      : %ss\n' "$uptime_s"
printf 'RAM         : %s/%s MB used (%s%%), budget %s MB, swap %s/%s MB\n' \
  "$mem_used" "$mem_total" "$mem_pct" "$RAM_APP_BUDGET_MB" "$swap_used" "$swap_total"
printf 'Disk /      : %s/%s GB used (%s%%), free %s GB (warn >= %s%%)\n' \
  "$disk_used_gb" "$disk_total_gb" "$disk_pct" "$disk_free_gb" "$DISK_WARN_PCT"
if [ "$disk_warn" = "true" ]; then
  printf 'WARNING     : disk usage >= %s%% — run cleanup-disk.sh\n' "$DISK_WARN_PCT"
fi
printf 'Services    : ssh=%s tailscaled=%s caddy=%s docker=%s ufw=%s\n' \
  "$ssh_svc" "$tailscale_svc" "$caddy_svc" "$docker_svc" "$ufw_svc"
printf 'Versions    : python=%s docker=%s\n' "$python_v" "$docker_v"
