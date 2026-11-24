variable "region" {
  description = "AWS region for this lab deployment."
  type        = string
  default     = "eu-central-1"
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
