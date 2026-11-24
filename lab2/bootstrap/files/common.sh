#!/bin/bash
# Helpers shared by the Ubuntu guest bootstrap scripts of the lab.
# Sourced after /opt/lab2/lab.env, which Terraform renders.

export DEBIAN_FRONTEND=noninteractive
readonly LAB2_DIR=/opt/lab2
readonly LAB2_MARKER="$LAB2_DIR/bootstrap.done"
readonly LAB2_INVENTORY="$LAB2_DIR/inventory.txt"
readonly LAB2_CREDENTIALS=/root/lab2-credentials

log() { printf '[lab2 %s] %s\n' "$(date -u +%FT%TZ)" "$*"; }

warn() { log "WARNING: $*"; }

die() {
  log "FAILED: $*"
  exit 1
}

retry() {
  local attempts=$1 delay=$2
  shift 2
  local attempt=1
  until "$@"; do
    if [ "$attempt" -ge "$attempts" ]; then
      log "giving up after $attempt attempts: $*"
      return 1
    fi
    log "attempt $attempt failed, retrying in ${delay}s: $*"
    attempt=$((attempt + 1))
    sleep "$delay"
  done
}

apt_get() { apt-get -o DPkg::Lock::Timeout=900 -qq "$@"; }

apt_update() { retry 10 20 apt_get update; }

apt_install() { retry 5 20 apt_get install -y --no-install-recommends "$@"; }

fetch() { retry 5 15 curl --fail --silent --show-error --location --retry 3 "$@"; }

# Polls an HTTP(S) endpoint until it answers, for services that take a while to come up
# behind a healthcheck-gated Compose stack.
wait_for_http() {
  local url=$1 attempts=${2:-60} delay=${3:-10}
  local attempt=1
  until curl --fail --silent --show-error --insecure --max-time 5 "$url" -o /dev/null; do
    if [ "$attempt" -ge "$attempts" ]; then
      return 1
    fi
    attempt=$((attempt + 1))
    sleep "$delay"
  done
}

record() {
  printf '%s\n' "$*" >>"$LAB2_INVENTORY"
  log "$*"
}

# Keeps the generated service credentials of this host out of Terraform state, user data
# and outputs. A Session Manager shell as root is the only way to read them.
store_credential() {
  install -d -m 0700 "$LAB2_CREDENTIALS"
  printf '%s\n' "$1" >>"$LAB2_CREDENTIALS/credentials.txt"
  chmod 0600 "$LAB2_CREDENTIALS/credentials.txt"
}

random_secret() { openssl rand -hex 24; }

set_hostname() {
  local wanted=$1
  printf 'preserve_hostname: true\n' >/etc/cloud/cloud.cfg.d/99-lab2-hostname.cfg
  hostnamectl set-hostname "$wanted"
  if ! grep -qE "^127\.0\.1\.1[[:space:]]+$wanted\$" /etc/hosts; then
    printf '127.0.1.1 %s\n' "$wanted" >>/etc/hosts
  fi
  record "hostname: $wanted"
}

# This is an isolated test lab: the shared AWS security group already allows every
# protocol and port within the lab subnet, so guest OS firewalls stay off and every lab
# host can reach every other lab host without a per-port allow list.

# Sysmon for Linux reports through syslog, which the Wazuh agent and the Wazuh manager
# already read from /var/log/syslog. Failure is not fatal: the eBPF collector depends on
# the running kernel, and the rest of the host configuration stays valid without it.
install_sysmon_linux() {
  local release
  release=$(
    . /etc/os-release
    printf '%s' "$VERSION_ID"
  )

  apt_install rsyslog
  systemctl enable --now rsyslog

  if ! fetch -o /tmp/packages-microsoft-prod.deb \
    "https://packages.microsoft.com/config/ubuntu/$release/packages-microsoft-prod.deb"; then
    warn "could not download the Microsoft package repository for Ubuntu $release"
    return 1
  fi

  apt_get install -y /tmp/packages-microsoft-prod.deb || {
    warn 'could not register the Microsoft package repository'
    return 1
  }
  apt_update
  apt_install sysmonforlinux || {
    warn 'could not install sysmonforlinux'
    return 1
  }

  if ! fetch -o "$LAB2_DIR/sysmonconfig-linux.xml" "$SYSMON_CONFIG_URL"; then
    warn 'could not download the Sysmon for Linux configuration'
    return 1
  fi

  if ! sysmon -accepteula -i "$LAB2_DIR/sysmonconfig-linux.xml"; then
    sysmon -accepteula -c "$LAB2_DIR/sysmonconfig-linux.xml" || {
      warn 'could not apply the Sysmon for Linux configuration'
      return 1
    }
  fi

  systemctl enable sysmon
  record "sysmonforlinux: $(dpkg-query -W -f='${Version}' sysmonforlinux) with $SYSMON_CONFIG_URL"
}

add_wazuh_repository() {
  install -d -m 0755 /usr/share/keyrings
  retry 5 15 bash -c 'curl --fail --silent --show-error --location https://packages.wazuh.com/key/GPG-KEY-WAZUH |
    gpg --batch --yes --no-default-keyring --keyring gnupg-ring:/usr/share/keyrings/wazuh.gpg --import'
  chmod 0644 /usr/share/keyrings/wazuh.gpg
  printf 'deb [signed-by=/usr/share/keyrings/wazuh.gpg] https://packages.wazuh.com/4.x/apt/ stable main\n' \
    >/etc/apt/sources.list.d/wazuh.list
  apt_update
}

# A classroom rerun must not pull a newer Wazuh release than the piloted one.
pin_wazuh_packages() {
  local package
  for package in "$@"; do
    apt-mark hold "$package"
  done
  if [ -f /etc/apt/sources.list.d/wazuh.list ]; then
    sed -i 's/^deb /# deb /' /etc/apt/sources.list.d/wazuh.list
  fi
  apt_get update || true
  record "wazuh packages held: $*, wazuh repository disabled"
}

install_wazuh_agent() {
  add_wazuh_repository
  WAZUH_MANAGER="$WAZUH_MANAGER_IP" \
    WAZUH_REGISTRATION_SERVER="$WAZUH_MANAGER_IP" \
    WAZUH_AGENT_NAME="$WAZUH_AGENT_NAME" \
    retry 5 20 apt_get install -y "wazuh-agent=$WAZUH_VERSION-1" ||
    die "could not install wazuh-agent $WAZUH_VERSION"
  pin_wazuh_packages wazuh-agent
  systemctl daemon-reload
  systemctl enable wazuh-agent
  record "wazuh-agent $WAZUH_VERSION enrolls as $WAZUH_AGENT_NAME against $WAZUH_MANAGER_IP"
}

# Adds a <localfile> block unless the same location is already collected, so neither a
# rerun nor a vendor default makes the agent read one log twice.
agent_collect_log() {
  local location=$1 format=$2 config=${3:-/var/ossec/etc/ossec.conf}
  if grep -qF "<location>$location</location>" "$config"; then
    log "already collecting $location"
    return 0
  fi
  python3 - "$config" "$location" "$format" <<'PYTHON'
import sys

config_path, location, log_format = sys.argv[1:4]
block = (
    "  <localfile>\n"
    "    <log_format>%s</log_format>\n"
    "    <location>%s</location>\n"
    "  </localfile>\n" % (log_format, location)
)
with open(config_path, encoding="utf-8") as handle:
    config = handle.read()
marker = "</ossec_config>"
index = config.rindex(marker)
with open(config_path, "w", encoding="utf-8") as handle:
    handle.write(config[:index] + block + config[index:])
PYTHON
  record "collecting $location as $format"
}

finish_bootstrap() {
  record "bootstrap finished at $(date -u +%FT%TZ)"
  touch "$LAB2_MARKER"
}
