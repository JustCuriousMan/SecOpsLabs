#!/bin/bash
# TheHive + Cassandra + Elasticsearch (Docker Compose) and Caldera on the same host.
set -uo pipefail
exec > >(tee -a /var/log/lab-bootstrap.log) 2>&1

. /opt/lab/lab.env
. /opt/lab/common.sh

readonly THEHIVE_DIR=/opt/thehive
readonly CALDERA_DIR=/opt/caldera
readonly SETUP_VENV=/opt/thehive/setup-venv
readonly THEHIVE_URL=http://127.0.0.1:9000
readonly THEHIVE_CREDENTIALS="$LAB_CREDENTIALS/thehive.txt"

if [ -f "$LAB_MARKER" ]; then
  log 'bootstrap already completed, nothing to do'
  exit 0
fi

log "configuring the $LAB_NAME TheHive and Caldera host"
set_hostname "$LAB_HOSTNAME"

apt_update
apt_install ca-certificates curl gnupg openssl python3 python3-venv python3-yaml git

install_sysmon_linux || warn 'continuing without Sysmon for Linux'

install_docker() {
  # A rerun must not restart the daemon, which would restart the running TheHive stack.
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    log "docker already installed: $(docker --version)"
    return 0
  fi

  install -d -m 0755 /etc/apt/keyrings
  fetch https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod 0644 /etc/apt/keyrings/docker.gpg
  local codename
  codename=$(
    . /etc/os-release
    printf '%s' "$VERSION_CODENAME"
  )
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu %s stable\n' \
    "$(dpkg --print-architecture)" "$codename" >/etc/apt/sources.list.d/docker.list
  apt_update
  apt_install docker-ce docker-ce-cli containerd.io docker-compose-plugin
  systemctl enable docker

  # Caps the per-container log file size so a noisy container cannot fill the volume
  # that the lab's TheHive data shares with everything else on this host.
  install -d -m 0755 /etc/docker
  cat >/etc/docker/daemon.json <<'JSON'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
JSON
  systemctl restart docker
  record "docker: $(docker --version)"
}

# Persistent volumes and the certificate/key pair the plan requires to survive a
# restart live as bind mounts, matching StrangeBee's own Compose layout.
layout_thehive() {
  install -d -m 0755 \
    "$THEHIVE_DIR"/cassandra/data "$THEHIVE_DIR"/cassandra/logs \
    "$THEHIVE_DIR"/elasticsearch/data "$THEHIVE_DIR"/elasticsearch/logs \
    "$THEHIVE_DIR"/thehive/config "$THEHIVE_DIR"/thehive/data/files "$THEHIVE_DIR"/thehive/logs \
    "$THEHIVE_DIR"/nginx/templates "$THEHIVE_DIR"/nginx/caldera-templates "$THEHIVE_DIR"/nginx/certs
  # Cassandra runs as user 1000:1000 (see docker-compose.yml below); its image symlinks
  # /opt/cassandra/logs to /var/log/cassandra, so this bind mount also carries the GC log.
  chown -R 1000:1000 "$THEHIVE_DIR"/cassandra
  # Elasticsearch's own entrypoint requires this ownership for its bind-mounted data dir.
  chown -R 1000:0 "$THEHIVE_DIR"/elasticsearch
}

generate_proxy_certificate() {
  if [ -f "$THEHIVE_DIR/nginx/certs/server.crt" ]; then
    return 0
  fi
  openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
    -keyout "$THEHIVE_DIR/nginx/certs/server.key" \
    -out "$THEHIVE_DIR/nginx/certs/server.crt" \
    -subj "/CN=$THEHIVE_PRIVATE_IP" \
    -addext "subjectAltName=IP:$THEHIVE_PRIVATE_IP" 2>/dev/null
  chmod 0600 "$THEHIVE_DIR/nginx/certs/server.key"
  record "thehive proxy certificate: self-signed, 10 years, CN/SAN $THEHIVE_PRIVATE_IP"
}

write_thehive_config() {
  install "$LAB_DIR/thehive-nginx.conf.template" "$THEHIVE_DIR/nginx/templates/default.conf.template"

  # TLS front end for Caldera, sharing the lab certificate. It runs on the host network
  # so it can reach Caldera's loopback-only listener.
  cat >"$THEHIVE_DIR/nginx/caldera-templates/default.conf.template" <<'CALDERA_NGINX'
server {
    listen ${SERVER_NAME}:8889 ssl;
    listen 127.0.0.1:8889 ssl;
    http2 on;
    server_name ${SERVER_NAME};

    ssl_certificate /etc/nginx/certs/server.crt;
    ssl_certificate_key /etc/nginx/certs/server.key;
    ssl_session_cache shared:SSL:1m;
    ssl_session_timeout 10m;

    proxy_read_timeout 600;
    proxy_send_timeout 600;
    client_max_body_size 2G;
    proxy_buffering off;

    location / {
        proxy_pass http://127.0.0.1:8888;
        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_http_version 1.1;
    }
}
CALDERA_NGINX

  # A rerun must keep the Elasticsearch password and TheHive secret the data was created with.
  if [ -f "$THEHIVE_DIR/.env" ] && [ -f "$THEHIVE_DIR/docker-compose.yml" ]; then
    log 'thehive configuration already written, keeping it'
    return 0
  fi

  local es_password
  es_password=$(random_secret)

  cat >"$THEHIVE_DIR/thehive/config/index.conf" <<CONF
db.janusgraph.index.search {
  backend = elasticsearch
  hostname = ["elasticsearch"]
  index-name = thehive
  elasticsearch.http.auth {
    type = "basic"
    basic {
      username = "elastic"
      password = "$es_password"
    }
  }
}
CONF

  cat >"$THEHIVE_DIR/thehive/config/secret.conf" <<CONF
play.http.secret.key="$(random_secret)"
CONF

  cat >"$THEHIVE_DIR/thehive/config/application.conf" <<'CONF'
include "/etc/thehive/secret.conf"

db.janusgraph.storage {
  backend = cql
  hostname = ["cassandra"]
  cql {
    cluster-name = thp
    keyspace = thehive
  }
}

include "/etc/thehive/index.conf"

storage {
  provider: localfs
  localfs {
    location: /opt/thp/thehive/files
  }
}

stream.longPolling.refresh: 45 seconds
play.http.context : "/"
play.http.parser.maxDiskBuffer: 1GB
play.http.parser.maxMemoryBuffer: 256kB
stream {
  get {
    maxAttempts = 5
    minBackoff = 100 milliseconds
    maxBackoff = 500 milliseconds
    randomFactor = 0.2
  }
}
CONF

  # StrangeBee's logback.xml: rotating application.log (10 MB x 10) plus console output.
  cat >"$THEHIVE_DIR/thehive/config/logback.xml" <<'LOGBACK'
<?xml version="1.0" encoding="UTF-8"?>
<configuration debug="false">

    <conversionRule conversionWord="coloredLevel"
                    converterClass="play.api.libs.logback.ColoredLevel"/>

    <appender name="FILE" class="ch.qos.logback.core.rolling.RollingFileAppender">
        <file>/var/log/thehive/application.log</file>
        <rollingPolicy class="ch.qos.logback.core.rolling.FixedWindowRollingPolicy">
            <fileNamePattern>/var/log/thehive/application.%i.log.zip</fileNamePattern>
            <minIndex>1</minIndex>
            <maxIndex>10</maxIndex>
        </rollingPolicy>
        <triggeringPolicy class="ch.qos.logback.core.rolling.SizeBasedTriggeringPolicy">
            <maxFileSize>10MB</maxFileSize>
        </triggeringPolicy>
        <encoder>
            <pattern>%date [%level] from %logger in %thread %replace(\(%X{userId}@%X{organisation}\) ){'\(@\)
                ',''}[%X{kamonTraceId}] %message%n%xException
            </pattern>
        </encoder>
    </appender>

    <appender name="STDOUT" class="ch.qos.logback.core.ConsoleAppender">
        <encoder>
            <pattern>%date %coloredLevel %logger{15} %replace(\(%X{userId}@%X{organisation}\) ){'\(@\)
                ',''}[%X{kamonTraceId}] %message%n%xException{10}
            </pattern>
        </encoder>
    </appender>

    <appender name="ASYNCFILE" class="ch.qos.logback.classic.AsyncAppender">
        <appender-ref ref="FILE"/>
    </appender>

    <appender name="ASYNCSTDOUT" class="ch.qos.logback.classic.AsyncAppender">
        <appender-ref ref="STDOUT"/>
    </appender>

    <!-- do not set the following logger to TRACE -->
    <logger name="org.thp.scalligraph.traversal" level="INFO"/>
    <logger name="org.reflections.Reflections" level="ERROR"/>
    <logger name="org.janusgraph.graphdb.database.management.ManagementLogger" level="OFF"/>
    <logger name="org.janusgraph.graphdb.database.IndexSerializer" level="ERROR"/>
    <logger name="org.apache.kafka" level="WARN"/>
    <logger name="org.docx4j" level="WARN"/>
    <logger name="org.docx4j.model.PropertyResolver" level="OFF" />
    <!-- Log Elasticsearch requests -->
    <!--<logger name="org.janusgraph.diskstorage.es.rest.RestElasticSearchClient" level="TRACE"/>-->
    <logger name="org.thp.scalligraph.models" level="INFO"/>
    <logger name="org.thp" level="INFO"/>

    <root level="INFO">
        <appender-ref ref="ASYNCFILE"/>
        <appender-ref ref="ASYNCSTDOUT"/>
    </root>

</configuration>
LOGBACK

  chown -R 1000:1000 "$THEHIVE_DIR/thehive"
  chmod 0600 "$THEHIVE_DIR/thehive/config/secret.conf" "$THEHIVE_DIR/thehive/config/index.conf"

  cat >"$THEHIVE_DIR/.env" <<ENV
UID=1000
GID=1000
cassandra_image_version=$CASSANDRA_IMAGE_VERSION
elasticsearch_image_version=$ELASTICSEARCH_IMAGE_VERSION
thehive_image_version=$THEHIVE_IMAGE_VERSION
nginx_image_version=$NGINX_IMAGE_VERSION
elasticsearch_password=$es_password
nginx_server_name=$THEHIVE_PRIVATE_IP
ENV
  chmod 0600 "$THEHIVE_DIR/.env"

  # Within the host's 8 GiB: heaps sized from StrangeBee's own 8 GiB "testing" profile,
  # which is the published starting point for a single host running all three services.
  cat >"$THEHIVE_DIR/docker-compose.yml" <<'COMPOSE'
services:
  cassandra:
    image: "cassandra:${cassandra_image_version}"
    container_name: cassandra
    hostname: cassandra
    restart: unless-stopped
    user: ${UID}:${GID}
    environment:
      - CASSANDRA_CLUSTER_NAME=TheHive
      - CASSANDRA_AUTHENTICATOR=PasswordAuthenticator
      - CASSANDRA_NUM_TOKENS=4
      - MAX_HEAP_SIZE=1024M
      - HEAP_NEWSIZE=256M
    volumes:
      - ./cassandra/data:/var/lib/cassandra
      - ./cassandra/logs:/var/log/cassandra
    deploy:
      resources:
        limits:
          memory: 2G
    memswap_limit: 2G
    networks:
      - thehive-network
    healthcheck:
      test: ["CMD-SHELL", "cqlsh -u cassandra -p cassandra -e 'describe keyspaces' || exit 1"]
      start_period: 120s
      interval: 10s
      timeout: 5s
      retries: 10

  elasticsearch:
    image: "elasticsearch:${elasticsearch_image_version}"
    container_name: elasticsearch
    hostname: elasticsearch
    restart: unless-stopped
    user: ${UID}:0
    environment:
      - http.host=0.0.0.0
      - discovery.type=single-node
      - cluster.name=hive
      - thread_pool.search.queue_size=100000
      - thread_pool.write.queue_size=100000
      - bootstrap.memory_lock=true
      - xpack.security.enabled=true
      - ELASTIC_PASSWORD=${elasticsearch_password}
      - ES_JAVA_OPTS=-Xms1G -Xmx1G
    volumes:
      - ./elasticsearch/data:/usr/share/elasticsearch/data
      - ./elasticsearch/logs:/usr/share/elasticsearch/logs
    ulimits:
      nofile:
        soft: 65536
        hard: 65536
    deploy:
      resources:
        limits:
          memory: 2G
    memswap_limit: 2G
    networks:
      - thehive-network
    healthcheck:
      test: ["CMD-SHELL", "curl -f -s -u 'elastic:${elasticsearch_password}' http://elasticsearch:9200/_cat/health || exit 1"]
      start_period: 60s
      interval: 10s
      timeout: 5s
      retries: 10

  thehive:
    image: "strangebee/thehive:${thehive_image_version}"
    container_name: thehive
    hostname: thehive
    restart: unless-stopped
    command: '--no-config --no-config-secret'
    user: ${UID}:${GID}
    environment:
      - |
        JAVA_OPTS=
          -Xms1280M
          -Xmx1280M
          -XX:MaxMetaspaceSize=400m
          -XX:ReservedCodeCacheSize=250m
    volumes:
      - ./thehive/config:/etc/thehive:ro
      - ./thehive/data/files:/opt/thp/thehive/files
      - ./thehive/logs:/var/log/thehive
    # Must exceed heap (1280M) + metaspace (400m) + code cache (250m) plus thread stacks
    # and direct buffers, otherwise the kernel OOM-kills the JVM during startup.
    deploy:
      resources:
        limits:
          memory: 2560M
    memswap_limit: 2560M
    networks:
      - thehive-network
    ports:
      # Loopback only: TheHive's application port stays off the lab subnet, matching
      # the plan's requirement to keep it internal to Compose.
      - '127.0.0.1:9000:9000'
    healthcheck:
      test: ["CMD-SHELL", "curl -s -f thehive:9000/api/status || exit 1"]
      start_period: 120s
      interval: 10s
      timeout: 5s
      retries: 10
    depends_on:
      elasticsearch:
        condition: service_healthy
      cassandra:
        condition: service_healthy

  nginx:
    image: "nginx:${nginx_image_version}"
    container_name: nginx
    hostname: nginx
    restart: unless-stopped
    environment:
      SERVER_NAME: "${nginx_server_name}"
    volumes:
      - ./nginx/templates:/etc/nginx/templates
      - ./nginx/certs:/etc/nginx/certs
    ports:
      # The lab subnet address, not the loopback: the Wazuh integration posts alerts
      # across the subnet, not from a local socket.
      - '${nginx_server_name}:8443:443'
      # SSM AWS-StartPortForwardingSession dials 127.0.0.1 on this host, so the student's
      # tunnel to 8443 needs a loopback listener too.
      - '127.0.0.1:8443:443'
    networks:
      - thehive-network
    deploy:
      resources:
        limits:
          memory: 512M
    depends_on:
      - thehive

  caldera-proxy:
    image: "nginx:${nginx_image_version}"
    container_name: caldera-proxy
    restart: unless-stopped
    network_mode: host
    environment:
      SERVER_NAME: "${nginx_server_name}"
    volumes:
      - ./nginx/caldera-templates:/etc/nginx/templates
      - ./nginx/certs:/etc/nginx/certs:ro
    deploy:
      resources:
        limits:
          memory: 128M

networks:
  thehive-network:
COMPOSE

  record "thehive stack pinned: cassandra $CASSANDRA_IMAGE_VERSION, elasticsearch $ELASTICSEARCH_IMAGE_VERSION, thehive $THEHIVE_IMAGE_VERSION, nginx $NGINX_IMAGE_VERSION"
  record "heaps: cassandra 1024M/256M, elasticsearch 1G, thehive 1280M (limits 2G/2G/2560M, nginx 512M)"
}

start_thehive_stack() {
  cd "$THEHIVE_DIR" || die "cannot enter $THEHIVE_DIR"
  docker compose up -d || die 'docker compose could not start the TheHive stack'
  retry 30 15 bash -c 'cd '"$THEHIVE_DIR"' && docker compose ps --status running | grep -q thehive' ||
    warn 'the thehive container did not report running yet'
}

report_thehive_state() {
  warn "thehive container: $(docker inspect thehive --format 'status={{.State.Status}} oom_killed={{.State.OOMKilled}} exit_code={{.State.ExitCode}} restarts={{.RestartCount}}' 2>&1)"
  docker logs --tail 40 thehive 2>&1 | sed 's/^/[thehive] /'
  dmesg 2>/dev/null | grep -i -E 'out of memory|oom-kill' | tail -5 | sed 's/^/[dmesg] /'
}

# The setup script needs thehive4py pinned the same as the Wazuh integration; a small
# venv keeps it off the system interpreter.
run_thehive_setup() {
  python3 -m venv "$SETUP_VENV"
  "$SETUP_VENV/bin/pip" install --no-cache-dir --upgrade pip >/dev/null
  "$SETUP_VENV/bin/pip" install --no-cache-dir "thehive4py==$THEHIVE4PY_VERSION" || {
    warn "could not install thehive4py $THEHIVE4PY_VERSION into the setup venv"
    return 1
  }

  wait_for_http "$THEHIVE_URL/api/status" 60 15 || {
    warn 'TheHive did not become reachable in time'
    report_thehive_state
    return 1
  }

  install -d -m 0700 "$LAB_CREDENTIALS"
  "$SETUP_VENV/bin/python3" "$LAB_DIR/thehive-setup.py" \
    --url "$THEHIVE_URL" \
    --org-name "$THEHIVE_ORG_NAME" \
    --admin-login "$THEHIVE_ADMIN_LOGIN" \
    --analyst-login "$THEHIVE_ANALYST_LOGIN" \
    --service-login "$THEHIVE_WAZUH_SERVICE_LOGIN" \
    >"$THEHIVE_CREDENTIALS.tmp" || {
    rm -f "$THEHIVE_CREDENTIALS.tmp"
    warn 'thehive-setup.py failed, see /var/log/lab-bootstrap.log'
    return 1
  }
  # Append: a rerun reports existing accounts without secrets and must not wipe the originals.
  cat "$THEHIVE_CREDENTIALS.tmp" >>"$THEHIVE_CREDENTIALS"
  rm -f "$THEHIVE_CREDENTIALS.tmp"
  chmod 0600 "$THEHIVE_CREDENTIALS"
  record "thehive organization provisioned: $THEHIVE_ORG_NAME (credentials in $THEHIVE_CREDENTIALS)"
  record 'next step: paste thehive_wazuh_service_apikey into lab-thehive-apikey on the wazuh host'
}

install_retention_timer() {
  local apikey
  apikey=$(grep '^thehive_wazuh_service_apikey=' "$THEHIVE_CREDENTIALS" | cut -d= -f2-)
  [ -n "$apikey" ] || {
    warn 'no service API key found, skipping the alert retention timer'
    return 1
  }

  install -o root -g root -m 0750 "$LAB_DIR/thehive-retention.py" /usr/local/sbin/thehive-retention.py
  install -d -m 0700 /etc/lab
  printf '%s\n' "$apikey" >/etc/lab/thehive-retention.key
  chmod 0600 /etc/lab/thehive-retention.key

  cat >/etc/systemd/system/lab-thehive-retention.service <<SERVICE
[Unit]
Description=Purge TheHive alerts older than the lab retention period
After=docker.service

[Service]
Type=oneshot
ExecStart=$SETUP_VENV/bin/python3 /usr/local/sbin/thehive-retention.py --url $THEHIVE_URL --apikey \${THEHIVE_RETENTION_KEY} --retention-days $THEHIVE_ALERT_RETENTION_DAYS
EnvironmentFile=/etc/lab/thehive-retention.env
SERVICE

  printf 'THEHIVE_RETENTION_KEY=%s\n' "$apikey" >/etc/lab/thehive-retention.env
  chmod 0600 /etc/lab/thehive-retention.env

  cat >/etc/systemd/system/lab-thehive-retention.timer <<'TIMER'
[Unit]
Description=Daily TheHive alert retention

[Timer]
OnCalendar=daily
Persistent=true

[Install]
WantedBy=timers.target
TIMER

  systemctl daemon-reload
  systemctl enable --now lab-thehive-retention.timer
  record "alert retention: $THEHIVE_ALERT_RETENTION_DAYS days, enforced daily by lab-thehive-retention.timer"
}

# Caldera builds its Vue front-end once at install time so the systemd unit only ever
# has to start the already-built server.
install_caldera() {
  if ! id caldera >/dev/null 2>&1; then
    useradd --system --home-dir "$CALDERA_DIR" --shell /usr/sbin/nologin caldera
  fi

  apt_install nodejs npm golang-go

  if [ ! -d "$CALDERA_DIR/.git" ]; then
    git clone --branch "$CALDERA_VERSION" --depth 1 --recursive \
      https://github.com/mitre/caldera.git "$CALDERA_DIR" ||
      die "could not clone caldera $CALDERA_VERSION"
  fi

  # Custom abilities and adversaries staged by the bootstrap template; Caldera loads
  # data/abilities and data/adversaries recursively at start-up.
  local kind
  for kind in abilities adversaries; do
    install -d -m 0755 "$CALDERA_DIR/data/$kind"
    cp -f /opt/lab/caldera/"$kind"/*.yml "$CALDERA_DIR/data/$kind/" ||
      die "could not install the custom caldera $kind"
  done
  record 'caldera: custom abilities and adversaries installed into /opt/caldera/data'

  python3 -m venv "$CALDERA_DIR/venv"
  "$CALDERA_DIR/venv/bin/pip" install --no-cache-dir --upgrade pip >/dev/null
  "$CALDERA_DIR/venv/bin/pip" install --no-cache-dir -r "$CALDERA_DIR/requirements.txt" ||
    die 'could not install caldera python requirements'

  if [ ! -d "$CALDERA_DIR/plugins/magma/dist" ]; then
    (cd "$CALDERA_DIR/plugins/magma" && npm install && npm run build) ||
      die 'could not build the caldera Vue front-end'
  fi

  if [ ! -f "$CALDERA_DIR/conf/local.yml" ]; then
    install -d -m 0700 "$LAB_CREDENTIALS"
    local secrets_file="$CALDERA_DIR/conf/local.yml.secrets"
    umask 077
    python3 - "$CALDERA_DIR" "$THEHIVE_PRIVATE_IP" <<'PYTHON' >"$secrets_file"
import secrets
import sys

import yaml

base_dir = sys.argv[1]
private_ip = sys.argv[2]
with open(f"{base_dir}/conf/default.yml", encoding="utf-8") as handle:
    config = yaml.safe_load(handle)

# Caldera itself stays on loopback; the caldera-proxy nginx terminates TLS on 8889
# for the lab subnet and for the SSM tunnel.
config["host"] = "127.0.0.1"
config["port"] = 8888
config["app.contact.http"] = f"https://{private_ip}:8889"
config["crypt_salt"] = secrets.token_hex(16)
config["encryption_key"] = secrets.token_hex(16)
config["users"] = {
    "red": {"admin": secrets.token_urlsafe(18)},
    "blue": {"blue": secrets.token_urlsafe(18)},
}
config["api_key_red"] = secrets.token_hex(16)
config["api_key_blue"] = secrets.token_hex(16)

with open(f"{base_dir}/conf/local.yml", "w", encoding="utf-8") as handle:
    yaml.safe_dump(config, handle, default_flow_style=False)

print("caldera_red_password=%s" % config["users"]["red"]["admin"])
print("caldera_blue_password=%s" % config["users"]["blue"]["blue"])
print("caldera_red_api_key=%s" % config["api_key_red"])
print("caldera_blue_api_key=%s" % config["api_key_blue"])
PYTHON
    # The secrets never touch the bootstrap log: this command's own stdout was
    # redirected straight to a 0600 file, so only the cat below writes them onward
    # into the protected credentials file before the temporary file is removed.
    cat "$secrets_file" >>"$THEHIVE_CREDENTIALS"
    chmod 0600 "$THEHIVE_CREDENTIALS"
    rm -f "$secrets_file"
  fi

  install -d -o caldera -g caldera -m 0750 /var/log/caldera
  chown -R caldera:caldera "$CALDERA_DIR"
  chmod 0600 "$CALDERA_DIR/conf/local.yml"

  cat >/etc/systemd/system/lab-caldera.service <<SERVICE
[Unit]
Description=MITRE Caldera ($CALDERA_VERSION)
After=network-online.target

[Service]
Type=simple
User=caldera
Group=caldera
WorkingDirectory=$CALDERA_DIR
ExecStart=$CALDERA_DIR/venv/bin/python3 server.py -E local
StandardOutput=append:/var/log/caldera/caldera.log
StandardError=append:/var/log/caldera/caldera.log
Restart=on-failure

[Install]
WantedBy=multi-user.target
SERVICE

  cat >/etc/logrotate.d/lab-caldera <<'LOGROTATE'
/var/log/caldera/caldera.log {
  daily
  rotate 5
  missingok
  notifempty
  compress
  maxsize 50M
  copytruncate
}
LOGROTATE

  systemctl daemon-reload
  systemctl enable --now lab-caldera.service
  record "caldera: $CALDERA_VERSION as a systemd service, UI on 127.0.0.1:8888 behind the TLS proxy on https://$THEHIVE_PRIVATE_IP:8889, agents contact that URL, logs capped at 50M x5"
}

install_docker
layout_thehive
generate_proxy_certificate
write_thehive_config
start_thehive_stack
thehive_ok=1
run_thehive_setup && install_retention_timer || thehive_ok=0

# Independent of TheHive's state, so a TheHive failure cannot leave the host without
# its agent and Caldera.
install_wazuh_agent
install_caldera

# The caldera log file exists only after install_caldera runs, so the agent is told
# about it afterward and restarted once to pick up the new <localfile> entry.
agent_collect_log /var/log/caldera/caldera.log json
systemctl restart wazuh-agent

{
  printf '\n=== docker compose ps (%s) ===\n' "$(date -u +%FT%TZ)"
  (cd "$THEHIVE_DIR" && docker compose ps)
  printf '\n=== caldera service status ===\n'
  systemctl --no-pager status lab-caldera.service || true
  printf '\n=== memory at idle ===\n'
  free -h
} >>"$LAB_INVENTORY" 2>&1

if [ "$thehive_ok" -ne 1 ]; then
  die 'TheHive provisioning failed; fix it and rerun /opt/lab/thehive-caldera.sh (the bootstrap marker was not written)'
fi

record "thehive dashboard: https://$THEHIVE_PRIVATE_IP:8443/ (credentials in $THEHIVE_CREDENTIALS)"
record "caldera ui: https://$THEHIVE_PRIVATE_IP:8889/ from the lab subnet (self-signed), or https://127.0.0.1:8889/ over an SSM tunnel (credentials in $THEHIVE_CREDENTIALS)"
record 'community license: request and activate manually, see plan.md section 4'
finish_bootstrap
