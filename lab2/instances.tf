data "aws_ssm_parameter" "ami" {
  for_each        = toset([for machine in var.machines : machine.ami_parameter])
  name            = each.value
  with_decryption = false
}

module "ec2" {
  source   = "./modules/ec2"
  for_each = var.machines

  name                  = "${local.name}-${each.key}"
  ami_id                = data.aws_ssm_parameter.ami[each.value.ami_parameter].value
  instance_type         = each.value.instance_type
  disk_gib              = each.value.disk_gib
  subnet_id             = aws_subnet.lab.id
  security_group_id     = aws_security_group.lab.id
  instance_profile_name = aws_iam_instance_profile.node.name
  key_pair_name         = each.key == "windows" ? var.key_pair_name : null
  private_ip            = local.addresses[each.key]

  # Windows EC2Launch does not support the gzip trick cloud-init uses for Linux, but its
  # single bootstrap script also stays well under the 16 KiB raw limit. The three Linux
  # hosts exceed that limit once their role script and helper files are staged, so they
  # go through user_data_base64 with gzip compression instead.
  user_data        = each.key == "windows" ? local.windows_user_data : null
  user_data_base64 = each.key == "windows" ? null : local.linux_user_data[each.key]
}
