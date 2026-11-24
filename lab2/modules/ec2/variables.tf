variable "name" {
  type = string
}

variable "ami_id" {
  type = string
}

variable "instance_type" {
  type = string
}

variable "disk_gib" {
  type = number
}

variable "subnet_id" {
  type = string
}

variable "security_group_id" {
  type = string
}

variable "instance_profile_name" {
  type = string
}

variable "key_pair_name" {
  type = string
}

variable "private_ip" {
  description = "Static private IP within the subnet, so bootstrap scripts on other hosts can address this one at plan time."
  type        = string
  default     = null
}

variable "user_data" {
  description = "Plaintext EC2 user data. Mutually exclusive with user_data_base64."
  type        = string
  default     = null
}

variable "user_data_base64" {
  description = "Pre-encoded (and optionally gzip-compressed) EC2 user data. Mutually exclusive with user_data."
  type        = string
  default     = null
}

variable "user_data_replace_on_change" {
  description = "Whether changing the user data replaces the instance instead of leaving it running with stale bootstrap content."
  type        = bool
  default     = true
}
