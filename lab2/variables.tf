variable "availability_zone" {
  description = "Availability zone for this lab deployment, the lab subnet and its EC2 instances."
  type        = string
  default     = "eu-central-1a"
}

variable "student_id" {
  description = "Short identifier used in resource names."
  type        = string
  default     = "student01"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{0,23}$", var.student_id))
    error_message = "Use 1 to 24 lowercase letters, digits or hyphens, starting with a letter or digit."
  }
}

variable "key_pair_name" {
  description = "Name of an existing EC2 RSA key pair in the selected region for decrypting the initial Windows Administrator password."
  type        = string
  default     = "student01-lab2"
}

variable "machines" {
  description = "EC2 configuration keyed by lab role. AMI parameters may include a pinned version suffix."
  type = map(object({
    ami_parameter = string
    instance_type = string
    disk_gib      = number
  }))

  validation {
    condition     = toset(keys(var.machines)) == toset(["wazuh", "thehive", "windows", "linux"])
    error_message = "Supply one machine for each role: wazuh, thehive, windows and linux."
  }
}

variable "app_versions" {
  description = "Pinned application versions for the later application release, so a classroom rerun does not pull newer software than the piloted one."
  type = object({
    wazuh         = string
    thehive4py    = string
    cassandra     = string
    elasticsearch = string
    thehive       = string
    nginx         = string
    caldera       = string
  })
  default = {
    wazuh         = "4.14.10"
    thehive4py    = "2.1.0"
    cassandra     = "4.1.12"
    elasticsearch = "8.19.25"
    thehive       = "5.8.2-1"
    nginx         = "1.31.9"
    caldera       = "5.3.0"
  }
}

variable "wazuh_indexer_heap" {
  description = "Wazuh indexer JVM heap (-Xms and -Xmx), sized to leave room for the manager and the dashboard within the wazuh host's 8 GiB."
  type        = string
  default     = "2g"
}

variable "wazuh_retention" {
  description = "Index state management retention for Wazuh alert/archive indices. The same limits cap the ingested Suricata EVE data, so one writer cannot consume the entire disk."
  type = object({
    days     = number
    max_size = string
  })
  default = {
    days     = 30
    max_size = "20gb"
  }
}

variable "wazuh_thehive_integration" {
  description = "Filters applied by the custom-w2thive integration before an alert reaches TheHive."
  type = object({
    min_rule_level        = number
    max_suricata_severity = number
  })
  default = {
    min_rule_level        = 3
    max_suricata_severity = 3
  }
}

variable "thehive_organization" {
  description = "The lab organization and user accounts provisioned in TheHive."
  type = object({
    name                 = string
    admin_login          = string
    analyst_login        = string
    service_login        = string
    alert_retention_days = number
  })
  default = {
    name                 = "SecOps Lab"
    admin_login          = "student-admin@lab2.local"
    analyst_login        = "student-analyst@lab2.local"
    service_login        = "wazuh-service@lab2.local"
    alert_retention_days = 14
  }
}

variable "sysmon_config_urls" {
  description = "Sysmon configuration profiles applied on the Windows and Linux hosts."
  type = object({
    windows = string
    linux   = string
  })
  default = {
    windows = "https://raw.githubusercontent.com/SwiftOnSecurity/sysmon-config/master/sysmonconfig-export.xml"
    linux   = "https://raw.githubusercontent.com/microsoft/MSTIC-Sysmon/refs/heads/main/linux/configs/collect-all.xml"
  }
}
