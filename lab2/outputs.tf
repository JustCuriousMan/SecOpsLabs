output "region" {
  value = local.region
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

output "application_urls" {
  description = "Web console addresses once the application bootstrap finishes. Reach them through the SSM port-forwarding tunnels in the README; generated credentials stay on each host under /root/lab2-credentials (or C:\\lab2 on Windows) and are never in Terraform state or outputs."
  value = {
    wazuh_dashboard = "https://${local.addresses.wazuh}/"
    thehive         = local.thehive_url
    caldera         = "http://127.0.0.1:8888/ (loopback on the thehive host, tunnel only)"
  }
}
