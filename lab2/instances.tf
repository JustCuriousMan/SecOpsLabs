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
}
