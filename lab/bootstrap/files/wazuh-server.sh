#!/bin/bash
# Wazuh all-in-one host: manager, indexer, dashboard and the TheHive integration.
set -uo pipefail
exec > >(tee -a /var/log/lab-bootstrap.log) 2>&1

. /opt/lab/lab.env
. /opt/lab/common.sh

readonly INSTALL_DIR=/root/wazuh-install
readonly PASSWORD_FILE="$LAB_CREDENTIALS/wazuh-passwords.txt"
readonly OSSEC_CONF=/var/ossec/etc/ossec.conf
readonly INTERNAL_OPTIONS=/var/ossec/etc/internal_options.conf
readonly WAZUH_PYTHON=/var/ossec/framework/python/bin/python3

if [ -f "$LAB_MARKER" ]; then
  log 'bootstrap already completed, nothing to do'
  exit 0
fi

log "configuring the $LAB_NAME Wazuh server"
set_hostname "$LAB_HOSTNAME"

apt_update
apt_install ca-certificates curl gnupg openssl tar jq python3 apt-transport-https

install_sysmon_linux || warn 'continuing without Sysmon for Linux'

install_wazuh_central() {
  install -d -m 0700 "$INSTALL_DIR"
  cd "$INSTALL_DIR" || die "cannot enter $INSTALL_DIR"
  fetch -o wazuh-install.sh "https://packages.wazuh.com/$WAZUH_MAJOR/wazuh-install.sh" ||
    die 'could not download the Wazuh installation assistant'
  chmod 0700 wazuh-install.sh
  # -i skips the hardware check: the lab host matches the documented minimum exactly.
  bash ./wazuh-install.sh -a -i -v || die 'the Wazuh installation assistant failed'

  install -d -m 0700 "$LAB_CREDENTIALS"
  tar -xf "$INSTALL_DIR/wazuh-install-files.tar" -O wazuh-install-files/wazuh-passwords.txt \
    >"$PASSWORD_FILE" || die 'could not read the generated Wazuh passwords'
  chmod 0600 "$PASSWORD_FILE"
  record "wazuh central components: $WAZUH_VERSION (all-in-one)"
}

indexer_admin_password() {
  grep -A1 "indexer_username: 'admin'" "$PASSWORD_FILE" |
    awk -F"'" '/indexer_password/ { print $2; exit }'
}

# The assistant sizes the indexer heap from total memory, which leaves too little for the
# manager, Filebeat and the dashboard on this host.
set_indexer_heap() {
  sed -i -E "s/^-Xms.*/-Xms$WAZUH_INDEXER_HEAP/; s/^-Xmx.*/-Xmx$WAZUH_INDEXER_HEAP/" \
    /etc/wazuh-indexer/jvm.options
  systemctl restart wazuh-indexer
  record "wazuh-indexer heap: $WAZUH_INDEXER_HEAP"
}

wait_for_indexer() {
  local password=$1
  retry 60 10 curl --fail --silent --show-error --insecure \
    -u "admin:$password" "https://127.0.0.1:9200/_cluster/health?wait_for_status=yellow&timeout=20s" \
    -o /dev/null
}

# One index state management policy caps the age and the size of every Wazuh index,
# including the Suricata alerts forwarded by the Linux endpoint, so a single writer
# cannot fill the volume of the host.
apply_index_retention() {
  local password=$1
  local policy="$LAB_DIR/ism-policy.json"

  cat >"$policy" <<JSON
{
  "policy": {
    "description": "$LAB_NAME retention: delete after $WAZUH_RETENTION_DAYS days or $WAZUH_RETENTION_MAX_SIZE",
    "default_state": "active",
    "ism_template": [
      {
        "index_patterns": ["wazuh-alerts-*", "wazuh-archives-*", "wazuh-states-*"],
        "priority": 100
      }
    ],
    "states": [
      {
        "name": "active",
        "actions": [],
        "transitions": [
          { "state_name": "delete", "conditions": { "min_index_age": "${WAZUH_RETENTION_DAYS}d" } },
          { "state_name": "delete", "conditions": { "min_size": "$WAZUH_RETENTION_MAX_SIZE" } }
        ]
      },
      { "name": "delete", "actions": [{ "delete": {} }], "transitions": [] }
    ]
  }
}
JSON

  retry 10 15 curl --fail --silent --show-error --insecure -u "admin:$password" \
    -X PUT "https://127.0.0.1:9200/_plugins/_ism/policies/$LAB_NAME-retention" \
    -H 'Content-Type: application/json' --data "@$policy" -o /dev/null ||
    warn 'could not create the index retention policy'

  # Existing indices predate the policy template and have to be attached explicitly.
  curl --fail --silent --show-error --insecure -u "admin:$password" \
    -X POST "https://127.0.0.1:9200/_plugins/_ism/add/wazuh-alerts-*,wazuh-archives-*" \
    -H 'Content-Type: application/json' \
    --data "{\"policy_id\":\"$LAB_NAME-retention\"}" -o /dev/null || true

  record "index retention: $WAZUH_RETENTION_DAYS days or $WAZUH_RETENTION_MAX_SIZE per index"
}

# Local rules keep the lesson detections separate from the shipped ruleset, which the
# packages overwrite on an upgrade.
install_local_ruleset() {
  cat >>/var/ossec/etc/decoders/local_decoder.xml <<'XML'

<decoder name="sysmon-linux">
  <program_name>^sysmon$</program_name>
</decoder>

<decoder name="sysmon-linux-event">
  <parent>sysmon-linux</parent>
  <regex>EventID&gt;(\d+)&lt;/EventID&gt;</regex>
  <order>sysmon.event_id</order>
</decoder>
XML

  cat >>/var/ossec/etc/rules/local_rules.xml <<'XML'

<group name="lab,sysmon_linux,">
  <rule id="100200" level="2">
    <decoded_as>sysmon-linux</decoded_as>
    <description>Sysmon for Linux event $(sysmon.event_id) on $(hostname)</description>
  </rule>

  <rule id="100201" level="5">
    <if_sid>100200</if_sid>
    <field name="sysmon.event_id">^1$</field>
    <description>Sysmon for Linux: process creation</description>
    <mitre>
      <id>T1059</id>
    </mitre>
  </rule>

  <rule id="100202" level="5">
    <if_sid>100200</if_sid>
    <field name="sysmon.event_id">^3$</field>
    <description>Sysmon for Linux: network connection</description>
  </rule>
</group>

<group name="lab,windows,">
  <!-- Child of 60600, not 60003: the shipped 60600 matches every informational
       Application event first, and analysisd does not evaluate later siblings. -->
  <rule id="100210" level="5">
    <if_sid>60600</if_sid>
    <field name="win.system.providerName">^labMarker$</field>
    <description>Lab marker event from the Windows endpoint: $(win.system.eventID)</description>
  </rule>
</group>
XML

  chown root:wazuh /var/ossec/etc/decoders/local_decoder.xml /var/ossec/etc/rules/local_rules.xml
  chmod 0660 /var/ossec/etc/decoders/local_decoder.xml /var/ossec/etc/rules/local_rules.xml
  record 'local ruleset: Sysmon for Linux rules 100200-100202 and Windows marker rule 100210'
}

# The alert handoff to TheHive. Terraform installs the wrapper, the script and the
# configuration block; the service API key is entered later through a protected session
# so that no key material reaches Terraform state, user data or SSM command text.
install_thehive_integration() {
  local integrations=/var/ossec/integrations

  retry 5 20 "$WAZUH_PYTHON" -m pip install --no-cache-dir "thehive4py==$THEHIVE4PY_VERSION" ||
    die "could not install thehive4py $THEHIVE4PY_VERSION into the Wazuh interpreter"

  install -o root -g wazuh -m 0750 "$LAB_DIR/custom-w2thive.py" "$integrations/custom-w2thive.py"

  cat >"$integrations/custom-w2thive" <<WRAPPER
#!/bin/sh
# Wazuh calls this wrapper with the alert file, the API key and the hook URL, in that
# order, and expects the integration to keep that argument order.
WPYTHON_BIN='$WAZUH_PYTHON'
SCRIPT_PATH="\$(dirname "\$0")/custom-w2thive.py"
"\$WPYTHON_BIN" "\$SCRIPT_PATH" "\$@" >>/var/ossec/logs/integrations.log 2>&1
WRAPPER
  chown root:wazuh "$integrations/custom-w2thive"
  chmod 0750 "$integrations/custom-w2thive"

  cat >/var/ossec/etc/w2thive.json <<JSON
{
  "lab": "$LAB_NAME",
  "min_rule_level": $INTEGRATION_MIN_RULE_LEVEL,
  "max_suricata_severity": $INTEGRATION_MAX_SURICATA_SEVERITY,
  "verify_tls": false
}
JSON
  chown root:wazuh /var/ossec/etc/w2thive.json
  chmod 0640 /var/ossec/etc/w2thive.json

  python3 - "$OSSEC_CONF" "$THEHIVE_URL" <<'PYTHON'
import sys

config_path, hook_url = sys.argv[1:3]
with open(config_path, encoding="utf-8") as handle:
    config = handle.read()

if "custom-w2thive" not in config:
    block = (
        "  <integration>\n"
        "    <name>custom-w2thive</name>\n"
        "    <hook_url>%s</hook_url>\n"
        "    <api_key>PENDING</api_key>\n"
        "    <alert_format>json</alert_format>\n"
        "  </integration>\n" % hook_url
    )
    marker = "</ossec_config>"
    index = config.rindex(marker)
    with open(config_path, "w", encoding="utf-8") as handle:
        handle.write(config[:index] + block + config[index:])
PYTHON

  install -m 0750 /dev/stdin /usr/local/sbin/lab-thehive-apikey <<'HELPER'
#!/bin/bash
# Stores TheHive service API key in the Wazuh manager configuration. Run it in a root
# Session Manager shell and paste the key generated on the TheHive host. The key is read
# without echo and never appears in a command line, an argument list or a shell history.
set -euo pipefail
config=/var/ossec/etc/ossec.conf

if [ "$(id -u)" -ne 0 ]; then
  printf 'Run this command as root.\n' >&2
  exit 1
fi

printf 'TheHive service API key: ' >&2
read -rs api_key
printf '\n' >&2

if [ -z "$api_key" ]; then
  printf 'No key entered, the configuration is unchanged.\n' >&2
  exit 1
fi

cp -p "$config" "$config.bak-$(date -u +%Y%m%dT%H%M%SZ)"
chmod 0640 "$config".bak-*
API_KEY="$api_key" python3 - "$config" <<'PYTHON'
import os
import re
import sys

config_path = sys.argv[1]
with open(config_path, encoding="utf-8") as handle:
    config = handle.read()

pattern = re.compile(
    r"(<integration>.*?<name>custom-w2thive</name>.*?<api_key>)(.*?)(</api_key>)",
    re.DOTALL,
)
if not pattern.search(config):
    raise SystemExit("the custom-w2thive integration block is missing from ossec.conf")

config = pattern.sub(lambda m: m.group(1) + os.environ["API_KEY"] + m.group(3), config, count=1)
with open(config_path, "w", encoding="utf-8") as handle:
    handle.write(config)
PYTHON

chown root:wazuh "$config"
chmod 0640 "$config"
/var/ossec/bin/wazuh-analysisd -t
systemctl restart wazuh-manager
printf 'Stored the key and restarted wazuh-manager. Watch /var/ossec/logs/integrations.log.\n' >&2
HELPER

  chown root:wazuh "$OSSEC_CONF"
  chmod 0640 "$OSSEC_CONF"
  record "thehive integration: custom-w2thive to $THEHIVE_URL, key pending"
  record "thehive integration filters: rule level >= $INTEGRATION_MIN_RULE_LEVEL, suricata severity <= $INTEGRATION_MAX_SURICATA_SEVERITY"
}

# The Vulnerability Detection module skips the manager host itself unless this internal
# option is flipped. The manager is restarted at the end of the script.
enable_manager_vulnerability_scan() {
  local option=vulnerability-detection.disable_scan_manager

  if grep -q "^$option=" "$INTERNAL_OPTIONS"; then
    sed -i "s/^$option=.*/$option=0/" "$INTERNAL_OPTIONS"
  else
    printf '\n%s=0\n' "$option" >>"$INTERNAL_OPTIONS"
  fi
  grep -q "^$option=0$" "$INTERNAL_OPTIONS" || die "could not set $option in $INTERNAL_OPTIONS"

  grep -q '<vulnerability-detection>' "$OSSEC_CONF" ||
    warn 'no vulnerability-detection block in ossec.conf, the module may be inactive'
  record 'vulnerability detection: manager host included in scans'
}

install_wazuh_central
admin_password=$(indexer_admin_password)
[ -n "$admin_password" ] || die 'could not determine the indexer admin password'

set_indexer_heap
wait_for_indexer "$admin_password" || warn 'the indexer did not report a healthy cluster in time'
apply_index_retention "$admin_password"

install_local_ruleset
install_thehive_integration
enable_manager_vulnerability_scan

/var/ossec/bin/wazuh-analysisd -t || die 'the manager configuration is not valid'
systemctl enable wazuh-manager wazuh-indexer wazuh-dashboard filebeat
systemctl restart wazuh-manager
pin_wazuh_packages wazuh-manager wazuh-indexer wazuh-dashboard filebeat

store_credential "wazuh dashboard: https://$WAZUH_MANAGER_IP/ user admin, password in $PASSWORD_FILE"
record "wazuh dashboard: https://$WAZUH_MANAGER_IP/ (admin credentials in $PASSWORD_FILE)"
record "next step: run lab-thehive-apikey to store TheHive service API key"
finish_bootstrap
