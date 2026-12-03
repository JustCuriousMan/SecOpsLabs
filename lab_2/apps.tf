# Guest application configuration for the later release: Wazuh, TheHive, Caldera,
# Suricata, the Wazuh-to-TheHive integration, and Sysmon on every host. Each role's
# user data stages the shared helpers and its own role script under /opt/lab (or
# C:\lab) and runs it; see bootstrap/*.tftpl and bootstrap/files/.

locals {
  wazuh_major = regex("^([0-9]+\\.[0-9]+)\\.", var.app_versions.wazuh)[0]

  agent_name = {
    thehive = "${local.name}-thehive"
    windows = "${local.name}-windows"
    linux   = "${local.name}-linux"
  }

  thehive_url = "https://${local.addresses.thehive}:8443"

  # Common values every Linux bootstrap script's lab.env needs, merged with role
  # specific values below. Terraform's templatefile() has no merge-at-call-site
  # shortcut for %{for} loops over a map, so this becomes the `vars` map used to
  # render each env_content string via a plain join().
  linux_common_env = {
    LAB_NAME           = local.name
    LAB_SUBNET_CIDR    = aws_subnet.lab.cidr_block
    SYSMON_CONFIG_URL  = var.sysmon_config_urls.linux
    WAZUH_VERSION      = var.app_versions.wazuh
    WAZUH_MANAGER_IP   = local.addresses.wazuh
    THEHIVE4PY_VERSION = var.app_versions.thehive4py
  }

  env = {
    wazuh = merge(local.linux_common_env, {
      LAB_HOSTNAME                      = "${local.name}-wazuh"
      WAZUH_MAJOR                       = local.wazuh_major
      WAZUH_INDEXER_HEAP                = var.wazuh_indexer_heap
      WAZUH_RETENTION_DAYS              = var.wazuh_retention.days
      WAZUH_RETENTION_MAX_SIZE          = var.wazuh_retention.max_size
      THEHIVE_URL                       = local.thehive_url
      INTEGRATION_MIN_RULE_LEVEL        = var.wazuh_thehive_integration.min_rule_level
      INTEGRATION_MAX_SURICATA_SEVERITY = var.wazuh_thehive_integration.max_suricata_severity
    })

    thehive = merge(local.linux_common_env, {
      LAB_HOSTNAME                 = "${local.name}-thehive"
      THEHIVE_PRIVATE_IP           = local.addresses.thehive
      WAZUH_AGENT_NAME             = local.agent_name.thehive
      CASSANDRA_IMAGE_VERSION      = var.app_versions.cassandra
      ELASTICSEARCH_IMAGE_VERSION  = var.app_versions.elasticsearch
      THEHIVE_IMAGE_VERSION        = var.app_versions.thehive
      NGINX_IMAGE_VERSION          = var.app_versions.nginx
      THEHIVE_ORG_NAME             = var.thehive_organization.name
      THEHIVE_ADMIN_LOGIN          = var.thehive_organization.admin_login
      THEHIVE_ANALYST_LOGIN        = var.thehive_organization.analyst_login
      THEHIVE_WAZUH_SERVICE_LOGIN  = var.thehive_organization.service_login
      THEHIVE_ALERT_RETENTION_DAYS = var.thehive_organization.alert_retention_days
      CALDERA_VERSION              = var.app_versions.caldera
    })

    linux = merge(local.linux_common_env, {
      LAB_HOSTNAME     = "${local.name}-linux"
      WAZUH_AGENT_NAME = local.agent_name.linux
    })
  }

  # Renders "KEY='value'\n" lines for templatefile's %{for} loop in lab-env.sh; values
  # are versions, URLs, IPs, numbers and emails, none of which contain a single quote.
  env_content = {
    for role, vars in local.env : role => join("\n", [for key, value in vars : "${key}='${value}'"])
  }

  bootstrap_files = fileset("${path.module}/bootstrap/files", "*")
  bootstrap_file_contents = {
    for filename in local.bootstrap_files : filename => file("${path.module}/bootstrap/files/${filename}")
  }

  # Custom Caldera abilities and adversaries, keyed "caldera/<kind>/<file>" relative to
  # /opt/lab; thehive-caldera.sh copies them into /opt/caldera/data.
  caldera_files = {
    for file_path in fileset("${path.module}/bootstrap/files", "caldera/{abilities,adversaries}/*.yml") :
    file_path => file("${path.module}/bootstrap/files/${file_path}")
  }

  role_script_name = {
    wazuh   = "wazuh-server.sh"
    thehive = "thehive-caldera.sh"
    linux   = "linux-endpoint.sh"
  }

  # Helper files beyond common.sh and the role script itself that each Linux role needs
  # staged alongside it.
  extra_files = {
    wazuh = { "custom-w2thive.py" = local.bootstrap_file_contents["custom-w2thive.py"] }
    thehive = merge(local.caldera_files, {
      "thehive-nginx.conf.template" = local.bootstrap_file_contents["thehive-nginx.conf.template"]
      "thehive-setup.py"            = local.bootstrap_file_contents["thehive-setup.py"]
      "thehive-retention.py"        = local.bootstrap_file_contents["thehive-retention.py"]
    })
    linux = { "suricata-configure.py" = local.bootstrap_file_contents["suricata-configure.py"] }
  }

  linux_user_data = {
    for role in ["wazuh", "thehive", "linux"] : role => base64gzip(templatefile(
      "${path.module}/bootstrap/linux-bootstrap.sh.tftpl",
      {
        env_content      = local.env_content[role]
        common_sh        = local.bootstrap_file_contents["common.sh"]
        extra_files      = local.extra_files[role]
        role_script_name = local.role_script_name[role]
        role_script      = local.bootstrap_file_contents[local.role_script_name[role]]
      }
    ))
  }

  windows_user_data = templatefile(
    "${path.module}/bootstrap/windows-bootstrap.ps1.tftpl",
    {
      lab_name             = local.name
      lab_hostname         = "${local.name}-windows"
      wazuh_version        = var.app_versions.wazuh
      wazuh_manager_ip     = local.addresses.wazuh
      wazuh_agent_name     = local.agent_name.windows
      sysmon_config_url    = var.sysmon_config_urls.windows
      windows_endpoint_ps1 = local.bootstrap_file_contents["windows-endpoint.ps1"]
    }
  )
}
