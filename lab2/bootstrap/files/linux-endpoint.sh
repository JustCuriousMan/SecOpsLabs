#!/bin/bash
# Linux endpoint: Suricata on the lab interface, plus the Wazuh agent and Sysmon.
set -uo pipefail
exec > >(tee -a /var/log/lab2-bootstrap.log) 2>&1

. /opt/lab2/lab.env
. /opt/lab2/common.sh

readonly SURICATA_CONFIG=/etc/suricata/suricata.yaml
readonly SURICATA_RULES=/var/lib/suricata/rules/suricata.rules

if [ -f "$LAB2_MARKER" ]; then
  log 'bootstrap already completed, nothing to do'
  exit 0
fi

log "configuring the $LAB_NAME Linux endpoint"
set_hostname "$LAB_HOSTNAME"

apt_update
apt_install ca-certificates curl gnupg openssl python3 iproute2

install_sysmon_linux || warn 'continuing without Sysmon for Linux'

# The AF_PACKET interface comes from the instance's own default route rather than a
# hardcoded guess, since the device name (ensN, eth0, ...) depends on the kernel driver
# and is not guaranteed across instance families.
detect_primary_interface() {
  local iface
  iface=$(ip -4 route list scope global | awk '/^default/ { print $5; exit }')
  if [ -z "$iface" ]; then
    die 'could not determine the primary network interface from the default route'
  fi
  printf '%s' "$iface"
}

install_suricata() {
  # suricata-update is only a Recommends of the suricata package on Debian/Ubuntu, so
  # apt_install's --no-install-recommends would otherwise leave it uninstalled.
  apt_install suricata suricata-update
  systemctl stop suricata

  local iface
  iface=$(detect_primary_interface)
  record "suricata capture interface: $iface (from the default route)"

  python3 "$LAB2_DIR/suricata-configure.py" "$SURICATA_CONFIG" \
    --interface "$iface" \
    --home-net "$LAB_SUBNET_CIDR" \
    --default-rule-path /var/lib/suricata/rules ||
    die 'could not edit suricata.yaml'

  record "suricata HOME_NET: $LAB_SUBNET_CIDR"
}

update_ruleset() {
  install -d -m 0755 /var/lib/suricata/rules
  # No sources are enabled, so suricata-update falls back to its documented default:
  # the Emerging Threats Open ruleset the plan asks for.
  retry 5 20 suricata-update --no-test || die 'suricata-update failed'

  [ -s "$SURICATA_RULES" ] || die 'suricata-update did not produce a rules file'

  local checksum rule_count
  checksum=$(sha256sum "$SURICATA_RULES" | awk '{print $1}')
  rule_count=$(grep -cE '^[^#[:space:]]' "$SURICATA_RULES")
  record "suricata ruleset: ET Open fetched $(date -u +%FT%TZ), sha256 $checksum, $rule_count rule lines"
}

validate_and_start_suricata() {
  suricata -T -c "$SURICATA_CONFIG" -v || die 'suricata.yaml did not validate'

  systemctl enable suricata
  systemctl restart suricata
  sleep 5
  systemctl is-active --quiet suricata || die 'suricata did not start'

  # Suricata logs engine startup, including the loaded rule count, to its own log file
  # rather than to the journal.
  local loaded
  loaded=$(grep -oE '[0-9]+ rules successfully loaded' /var/log/suricata/suricata.log | tail -1)
  if [ -z "$loaded" ]; then
    warn 'could not confirm the loaded rule count from /var/log/suricata/suricata.log'
  elif [ "${loaded%% *}" -eq 0 ]; then
    die 'suricata loaded zero rules'
  fi
  record "suricata service: ${loaded:-status unknown, check /var/log/suricata/suricata.log}"
}

install_suricata
update_ruleset
validate_and_start_suricata

install_wazuh_agent
# Verified to survive log rotation: Wazuh's agent reopens a <location> file by path on
# its next read, so a rotated eve.json (renamed, then recreated by Suricata) is picked
# up again without an agent restart.
agent_collect_log /var/log/suricata/eve.json json
systemctl restart wazuh-agent

{
  printf '\n=== suricata startup log (tail) ===\n'
  tail -n 50 /var/log/suricata/suricata.log
} >>"$LAB2_INVENTORY" 2>&1

record "next step: Suricata observes traffic on this host's interface; the Windows endpoint supplies the host-event evidence"
finish_bootstrap
