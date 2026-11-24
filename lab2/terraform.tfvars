region        = "eu-central-1"
student_id    = "student01"
key_pair_name = "student01-lab2"

machines = {
  soc = {
    ami_parameter = "/aws/service/canonical/ubuntu/server/noble/stable/current/amd64/hvm/ebs-gp3/ami-id"
    instance_type = "t3a.large"
    disk_gib      = 80
  }
  caldera = {
    ami_parameter = "/aws/service/canonical/ubuntu/server/noble/stable/current/amd64/hvm/ebs-gp3/ami-id"
    instance_type = "t3a.large"
    disk_gib      = 30
  }
  windows = {
    ami_parameter = "/aws/service/ami-windows-latest/Windows_Server-2022-English-Full-Base"
    instance_type = "t3a.medium"
    disk_gib      = 50
  }
  linux = {
    ami_parameter = "/aws/service/canonical/ubuntu/server/noble/stable/current/amd64/hvm/ebs-gp3/ami-id"
    instance_type = "t3a.medium"
    disk_gib      = 30
  }
}
