# Security Operations Lab 2

Run Terraform on your laptop to create your own four-machine lab. The default region is Frankfurt (`eu-central-1`). Version 1 provisions base operating systems and Session Manager connectivity. Application installation is a later phase of the [deployment plan](plan.md).

| Role | Operating system | Instance | vCPU / RAM | Encrypted gp3 |
|---|---|---|---|---|
| `soc` · Wazuh and TheHive | Ubuntu 24.04 | `t3a.large` | 2 / 8 GiB | 80 GiB |
| `caldera` | Ubuntu 24.04 | `t3a.large` | 2 / 8 GiB | 30 GiB |
| `windows` | Windows Server 2022 Desktop Experience | `t3a.medium` | 2 / 4 GiB | 50 GiB |
| `linux` · Suricata endpoint | Ubuntu 24.04 | `t3a.medium` | 2 / 4 GiB | 30 GiB |

All four machines share one subnet in your own VPC. Use their **private IPs** to communicate on any protocol or port. The shared security group allows all subnet traffic, and the VPC's default network ACL permits it. Guest firewalls and service listeners still apply. Auto-assigned public IPv4 addresses and an internet gateway provide outbound connectivity. Laptop access goes through Session Manager. The security group has no internet ingress rules.

## Deploy from your laptop

1. Use your own student AWS account or course sandbox, local working copy, and AWS profile. You need Terraform 1.x, AWS CLI v2, the Session Manager plugin, and an RDP client. The shell examples below use Bash or Zsh and `jq`. Your AWS identity needs permission to manage the EC2/VPC resources, read the public AMI parameters, create and pass the EC2 instance role, and start SSM sessions. The instance profile lets the machines register with SSM. The course account administrator supplies the student-side permissions. [AWS session prerequisites](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-prerequisites.html)
2. In the target region, create or select an EC2 **RSA key pair** whose PEM private key you hold. Terraform associates this launch key only with the Windows instance so you can decrypt its initial `Administrator` password for RDP. Keep the private key outside the project. [EC2 key pairs](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-key-pairs.html)
3. From the project root, prepare your local settings. Set `student_id`, `key_pair_name`, and optionally `region` in the copied file. The `machines` map controls each instance's image, size, and disk.

```sh
cd lab2
cp terraform.tfvars.example terraform.tfvars
export AWS_PROFILE=your-student-profile
aws sts get-caller-identity
```

4. After editing `terraform.tfvars`, deploy from the same directory. The example uses regional AMI lookup parameters. A new image can cause instance replacement on a later plan. For a repeatable course image, append the published parameter version, e.g. `:7` if version 7 is the chosen image in your region. Review replacement actions before applying. [Ubuntu image parameters](https://documentation.ubuntu.com/aws/aws-how-to/instances/build-cloudformation-templates/) · [Windows image parameters](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/finding-an-ami-parameter-store.html)

```sh
terraform init
terraform validate
terraform plan -out=lab2.tfplan
terraform apply lab2.tfplan
terraform output instances
```

## Connect through Session Manager

In a terminal in `lab2/` with the same AWS profile, load your instance IDs. Wait for the four targets to report `Online`. First boot can take a few minutes.

```sh
export AWS_REGION="$(terraform output -raw region)"
instance_id() { terraform output -json instances | jq -r --arg role "$1" '.[$role].id'; }
SOC_ID=$(instance_id soc)
CALDERA_ID=$(instance_id caldera)
LINUX_ID=$(instance_id linux)
WINDOWS_ID=$(instance_id windows)
aws ssm describe-instance-information \
  --filters "Key=InstanceIds,Values=$SOC_ID,$CALDERA_ID,$LINUX_ID,$WINDOWS_ID" \
  --query 'InstanceInformationList[].[InstanceId,PingStatus]' --output table
```

**Shell or PowerShell.** Run `aws ssm start-session --target "$LINUX_ID"` for a Linux shell. Use `"$WINDOWS_ID"` for PowerShell.

**RDP and web consoles.** Define this function in the terminal that has the instance IDs. Keep each tunnel running while using its client. For simultaneous tunnels, initialize the variables and function in each terminal. [AWS port forwarding](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-sessions-start.html)

```sh
forward() {
  aws ssm start-session --target "$1" --document-name AWS-StartPortForwardingSession \
    --parameters "portNumber=$2,localPortNumber=$3"
}
```

| Service | Tunnel command | Open on your laptop |
|---|---|---|
| Windows Remote Desktop | `forward "$WINDOWS_ID" 3389 13389` | RDP client → `127.0.0.1:13389` |
| Wazuh, after installation | `forward "$SOC_ID" 443 9443` | `https://localhost:9443` |
| TheHive, after installation | `forward "$SOC_ID" 8443 8443` | `https://localhost:8443` |
| Caldera, after installation | `forward "$CALDERA_ID" 8888 8888` | `http://localhost:8888` for an HTTP listener |

For RDP, use the local Windows `Administrator` account. In the EC2 console select your Windows instance → **Connect** → **RDP client** → **Get password**, then decrypt with your launch key. This requires `ec2:GetPasswordData`. For web access, use the actual listener port and scheme once you install the tool. [AWS Windows RDP guide](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/connect-rdp.html)

## Finish the lab

Keep your local state for subsequent sessions. Four running machines consume eight Standard On-Demand vCPUs. Stopping them between classes preserves the disks and their storage charges. Once you have exported your work, run `terraform destroy` from your own `lab2/` directory with the same profile and review the plan. Destruction deletes the lab instances and their root volumes.
