output "region" {
  value = var.region
}

output "instances" {
  description = "Session Manager targets and addresses for traffic within the lab."
  value = {
    for role, machine in module.ec2 : role => {
      id         = machine.id
      private_ip = machine.private_ip
    }
  }
}
