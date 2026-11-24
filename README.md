# Security Operations Lab 2

Run Terraform on your laptop to create your own four-machine lab. The default region is Frankfurt (`eu-central-1`). Version 1 provisions base operating systems and Session Manager connectivity. Application installation is a later phase of the [deployment plan](plan.md).

| Role | Operating system | Instance | vCPU / RAM | Encrypted gp3 |
|---|---|---|---|---|
| `wazuh` · Wazuh all-in-one | Ubuntu 24.04 | `t3a.large` | 2 / 8 GiB | 60 GiB |
| `thehive` · TheHive and Caldera | Ubuntu 24.04 | `t3a.large` | 2 / 8 GiB | 50 GiB |
| `windows` | Windows Server 2022 Full Base (Desktop Experience) | `t3a.medium` | 2 / 4 GiB | 50 GiB |
| `linux` · Suricata endpoint | Ubuntu 24.04 | `t3a.medium` | 2 / 4 GiB | 30 GiB |

All four machines share one subnet in your own VPC. Use their **private IPs** to communicate on any protocol or port. The shared security group allows all subnet traffic, and the VPC's default network ACL permits it. Guest firewalls and service listeners still apply. Auto-assigned public IPv4 addresses and an internet gateway provide outbound connectivity. Laptop access goes through Session Manager. The security group has no internet ingress rules.

## Deploy from your laptop

Use your assigned student AWS account or a personal AWS account and a local copy of this project. Your AWS identity needs permission to manage the EC2 and VPC resources, read the public AMI parameters, create and pass the EC2 instance role, and start SSM sessions. The course administrator provides these permissions for student accounts. [AWS session prerequisites](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-prerequisites.html)

### 1. Install the tools

Install Terraform 1.x, AWS CLI v2, and the Session Manager plugin. The Session Manager examples use `jq` on macOS and Linux or built-in JSON parsing on Windows. Use the RDP client listed for your OS to connect to the Windows instance.

**Windows (64-bit, PowerShell).** Use WinGet from Microsoft's App Installer. Run the installers in an administrator PowerShell and follow their prompts. Open a new PowerShell window afterward so it picks up the updated PATH. Windows includes Remote Desktop Connection (`mstsc.exe`). [WinGet setup](https://learn.microsoft.com/en-us/windows/package-manager/winget/) · [AWS CLI installer](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) · [Session Manager installer](https://docs.aws.amazon.com/systems-manager/latest/userguide/install-plugin-windows.html)

```powershell
winget install --id Hashicorp.Terraform --exact --source winget
Start-Process msiexec.exe -ArgumentList '/i', 'https://awscli.amazonaws.com/AWSCLIV2.msi' -Wait

$ssmInstaller = Join-Path $env:TEMP 'SessionManagerPluginSetup.exe'
Invoke-WebRequest -UseBasicParsing -Uri 'https://s3.amazonaws.com/session-manager-downloads/plugin/latest/windows/SessionManagerPluginSetup.exe' -OutFile $ssmInstaller
Start-Process -FilePath $ssmInstaller -Wait
```

**macOS 15 or later (Terminal).** If you need Homebrew, install it first and follow the installer's shell setup instructions so `brew` is on your PATH. [Homebrew setup](https://brew.sh/)

```sh
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
```

Install the lab tools and Windows App for RDP. [Terraform package](https://developer.hashicorp.com/terraform/install) · [Windows App](https://formulae.brew.sh/cask/windows-app)

```sh
brew tap hashicorp/tap
brew install hashicorp/tap/terraform awscli jq
brew install --cask session-manager-plugin windows-app
```

**Linux (Ubuntu or Debian, x86_64 or ARM64).** These commands install the CLI tools and Remmina with RDP support. For other distributions, use the vendor's Linux packages and your distribution's RDP client. [Terraform packages](https://developer.hashicorp.com/terraform/install) · [AWS CLI installer](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) · [Session Manager packages](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)

```sh
sudo apt update
sudo apt install -y ca-certificates curl gnupg unzip groff less jq remmina remmina-plugin-rdp

curl -fsSL https://apt.releases.hashicorp.com/gpg |
  sudo gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
distro_codename=$(. /etc/os-release; printf '%s' "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $distro_codename main" |
  sudo tee /etc/apt/sources.list.d/hashicorp.list
sudo apt update
sudo apt install -y terraform

(
  set -e
  cd "$(mktemp -d)"
  aws_arch=$(uname -m)
  case "$aws_arch" in
    x86_64) ssm_arch=ubuntu_64bit ;;
    aarch64) ssm_arch=ubuntu_arm64 ;;
  esac
  curl -fsSLo awscliv2.zip "https://awscli.amazonaws.com/awscli-exe-linux-$aws_arch.zip"
  unzip -q awscliv2.zip
  sudo ./aws/install
  curl -fsSLo session-manager-plugin.deb "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/$ssm_arch/session-manager-plugin.deb"
  sudo dpkg -i session-manager-plugin.deb
)
```

Verify that Terraform reports version 1.x, the AWS CLI reports `aws-cli/2.x`, and the Session Manager plugin prints a version.

```sh
terraform version
aws --version
session-manager-plugin --version
```

### 2. Create the AWS profile

Choose the instructions for your AWS account. The AWS CLI commands work on Windows, macOS, and Linux.

#### Course AWS account with SSO

Create the `lab2-student` profile using the access portal URL and SSO region from the course administrator. Sign in with your course credentials, then select your assigned account and role. For the default **client region**, enter `eu-central-1` or the region assigned to your lab. Use `json` for the output format. [AWS SSO setup](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-sso.html)

```sh
aws configure sso --profile lab2-student
aws sso login --profile lab2-student
```

When your SSO session expires, run `aws sso login --profile lab2-student` again.

#### Personal AWS account without SSO

1. In the AWS console, use an IAM user with the lab permissions listed above. If you need an access key, open **IAM → Users**, choose the user, then select **Security credentials → Create access key → Command Line Interface (CLI)**. Save the access key ID and secret access key securely. [AWS IAM user setup](https://docs.aws.amazon.com/cli/latest/userguide/cli-authentication-user.html)
2. Create the `lab2-personal` profile. Enter the access key ID and secret access key, your lab region (default `eu-central-1`), and `json` when prompted. [AWS profile and credentials files](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-files.html)

   ```sh
   aws configure --profile lab2-personal
   ```

   If your access keys came with a session token, also set `aws_session_token` under `[lab2-personal]` in your shared credentials file. The default path is `%USERPROFILE%\.aws\credentials` on Windows and `~/.aws/credentials` on macOS and Linux. When the credentials expire, rerun `aws configure --profile lab2-personal` with the new keys and replace the token. Keep credentials outside the project.

### 3. Select and verify the profile

In each terminal you use for the lab, clear any previously exported credentials and set `AWS_PROFILE`. The commands below use `lab2-student` for the course account. Substitute `lab2-personal` for a personal account. The AWS CLI and Terraform's AWS provider both use the selected profile. [Terraform AWS provider authentication](https://registry.terraform.io/providers/hashicorp/aws/latest/docs#authentication-and-configuration)

**Windows (PowerShell)**

```powershell
Remove-Item Env:AWS_DEFAULT_PROFILE, Env:AWS_ACCESS_KEY_ID, Env:AWS_SECRET_ACCESS_KEY,
    Env:AWS_SESSION_TOKEN, Env:AWS_SECURITY_TOKEN, Env:AWS_ACCESS_KEY, Env:AWS_SECRET_KEY,
    Env:AWS_ROLE_ARN, Env:AWS_WEB_IDENTITY_TOKEN_FILE -ErrorAction SilentlyContinue
$env:AWS_PROFILE = 'lab2-student'
aws sts get-caller-identity --output table --no-cli-pager
```

**macOS and Linux (Bash or Zsh)**

```sh
unset AWS_DEFAULT_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN \
  AWS_SECURITY_TOKEN AWS_ACCESS_KEY AWS_SECRET_KEY AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE
export AWS_PROFILE=lab2-student
aws sts get-caller-identity --output table --no-cli-pager
```

Check that `Account` and `Arn` match the AWS account and identity you intend to use before running Terraform. Keep using this terminal for Terraform commands. Repeat this step in any new terminal.

Then check your On-Demand vCPU quota in the lab region. The four machines need **8** Standard On-Demand vCPUs, and a new account can have a lower limit. If the reported value is below 8, request an increase in the **Service Quotas** console for *Running On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances* and wait for approval before applying. [AWS service quotas](https://docs.aws.amazon.com/ec2/latest/instancetypes/ec2-instance-quotas.html)

```sh
aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A --query 'Quota.[QuotaName,Value]' --output text --no-cli-pager
```

### 4. Create the Windows EC2 key pair

The Windows instance uses an EC2 **RSA key pair** so you can decrypt its initial `Administrator` password for RDP. Create the key pair in the AWS account you verified in step 3 and the region you plan to deploy to. The examples use `student01-lab2` in Frankfurt (`eu-central-1`). You can reuse an existing RSA key pair in that account and region if you have the matching `.pem` file.

EC2 provides the private key only when it creates the key pair. Keep the `.pem` file in a private folder outside this project. [AWS key pair creation guide](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/create-key-pairs.html)

#### AWS console

1. Open the EC2 console in the verified AWS account. Use the region selector to choose **Europe (Frankfurt)** or your chosen deployment region. [EC2 console](https://console.aws.amazon.com/ec2/)
2. In the left menu, go to **Network & Security → Key Pairs → Create key pair**.
3. Enter `student01-lab2` or another available **Name**. Choose **RSA** for the key pair type and **.pem** for the private key file format.
4. Choose **Create key pair**. The browser downloads the private key. Move it to a private folder in your home directory, such as `.ssh`, and record the key pair name and region.

#### AWS CLI

Run the commands in the terminal where you selected and verified `AWS_PROFILE`. Change the region and key name at the top of the example if needed. Creating a key pair requires `ec2:CreateKeyPair`. [AWS CLI key pair guide](https://docs.aws.amazon.com/cli/latest/userguide/cli-services-ec2-keypairs.html)

**Windows (PowerShell)**

```powershell
& {
    $region = 'eu-central-1'
    $keyName = 'student01-lab2'
    $keyDir = Join-Path $env:USERPROFILE '.ssh'
    $pemPath = Join-Path $keyDir "$keyName.pem"

    New-Item -ItemType Directory -Path $keyDir -Force -ErrorAction Stop | Out-Null
    if (Test-Path -LiteralPath $pemPath) {
        throw "A private key file already exists at $pemPath. Choose an unused key name."
    }

    $keyMaterial = aws ec2 create-key-pair --region $region --key-name $keyName `
        --key-type rsa --key-format pem --query 'KeyMaterial' --output text --no-cli-pager
    if ($LASTEXITCODE -ne 0 -or -not $keyMaterial) {
        throw 'EC2 key pair creation failed.'
    }
    $keyMaterial | Out-File -LiteralPath $pemPath -Encoding ascii -NoClobber -ErrorAction Stop
}
```

**macOS and Linux (Bash or Zsh)**

```sh
(
  set -euC
  umask 077
  region=eu-central-1
  key_name=student01-lab2
  key_dir="$HOME/.ssh"
  pem_path="$key_dir/$key_name.pem"

  mkdir -p "$key_dir"
  if [ -e "$pem_path" ]; then
    printf 'A private key file already exists at %s. Choose an unused key name.\n' "$pem_path" >&2
    exit 1
  fi

  key_material=$(aws ec2 create-key-pair --region "$region" --key-name "$key_name" \
    --key-type rsa --key-format pem --query 'KeyMaterial' --output text --no-cli-pager)
  printf '%s\n' "$key_material" > "$pem_path"
  chmod 400 "$pem_path"
)
```

The CLI examples save `student01-lab2.pem` in the `.ssh` folder in your home directory. For either creation method, you can check the key name and type on the EC2 **Key Pairs** page or run this read-only check with the same name and region. The output should show the key name and `rsa`. [AWS CLI verification reference](https://docs.aws.amazon.com/cli/latest/reference/ec2/describe-key-pairs.html)

```sh
aws ec2 describe-key-pairs --region eu-central-1 --key-names student01-lab2 --query 'KeyPairs[0].[KeyName,KeyType]' --output text --no-cli-pager
```

### 5. Configure and deploy the lab

From the project root, enter `lab2/`. This command works in PowerShell, Bash, and Zsh.

```sh
cd lab2
```

Edit `terraform.tfvars` for your deployment. This file ships with the project and holds the four machine definitions along with the values that override the defaults in `variables.tf`.

- Set `key_pair_name` to the EC2 key pair name from step 4 and `region` to the region where you created it.
- Set `student_id` to a short identifier for the resource names. Keep the same identifier when working with an existing deployment. Terraform applies the shared `Lab = "SecOps lab"` tag to supported resources.
- Use the `machines` map to change an instance's image, size, or disk.

The supplied machine settings use regional AMI lookup parameters that always resolve to the current image, so a new release can cause instance replacement on a later plan. For a repeatable course image, append the published parameter version to the parameter name in `machines`, such as `/aws/service/ami-windows-latest/Windows_Server-2022-English-Full-Base:73`. Read the current version in your region first. [Ubuntu image parameters](https://documentation.ubuntu.com/aws/aws-how-to/instances/build-cloudformation-templates/) · [Windows image parameters](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/finding-an-ami-parameter-store.html)

```sh
aws ssm get-parameter --name /aws/service/canonical/ubuntu/server/noble/stable/current/amd64/hvm/ebs-gp3/ami-id --query 'Parameter.Version' --output text --no-cli-pager
aws ssm get-parameter --name /aws/service/ami-windows-latest/Windows_Server-2022-English-Full-Base --query 'Parameter.Version' --output text --no-cli-pager
```

Run these commands from `lab2/` in the terminal where you selected the profile.

```sh
terraform init
terraform validate
terraform plan -out=lab2.tfplan
```

Review the plan, including any replacement actions. Apply the saved plan in the same terminal once the changes match what you expect.

```sh
terraform apply lab2.tfplan
terraform output instances
```

## Connect through Session Manager

In a terminal in `lab2/` with the same AWS profile, load your instance IDs. Wait for the four targets to report `Online`. First boot can take a few minutes.

**Windows (PowerShell)**

```powershell
$env:AWS_REGION = terraform output -raw region
$instances = terraform output -json instances | ConvertFrom-Json
$WAZUH_ID = $instances.wazuh.id
$THEHIVE_ID = $instances.thehive.id
$LINUX_ID = $instances.linux.id
$WINDOWS_ID = $instances.windows.id
aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$WAZUH_ID,$THEHIVE_ID,$LINUX_ID,$WINDOWS_ID" `
    --query 'InstanceInformationList[].[InstanceId,PingStatus]' --output table
```

**macOS and Linux (Bash or Zsh)**

```sh
export AWS_REGION="$(terraform output -raw region)"
instance_id() { terraform output -json instances | jq -r --arg role "$1" '.[$role].id'; }
WAZUH_ID=$(instance_id wazuh)
THEHIVE_ID=$(instance_id thehive)
LINUX_ID=$(instance_id linux)
WINDOWS_ID=$(instance_id windows)
aws ssm describe-instance-information \
  --filters "Key=InstanceIds,Values=$WAZUH_ID,$THEHIVE_ID,$LINUX_ID,$WINDOWS_ID" \
  --query 'InstanceInformationList[].[InstanceId,PingStatus]' --output table
```

**Shell or PowerShell.** Run `aws ssm start-session --target "$LINUX_ID"` for a Linux shell. Use `"$WINDOWS_ID"` for PowerShell.

**RDP and web consoles.** Define this function in the terminal that has the instance IDs. Keep each tunnel running while using its client. For simultaneous tunnels, initialize the variables and function in each terminal. [AWS port forwarding](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-sessions-start.html)

**Windows (PowerShell)**

```powershell
function forward($Target, $RemotePort, $LocalPort) {
    aws ssm start-session --target "$Target" --document-name AWS-StartPortForwardingSession `
        --parameters "portNumber=$RemotePort,localPortNumber=$LocalPort"
}
```

**macOS and Linux (Bash or Zsh)**

```sh
forward() {
  aws ssm start-session --target "$1" --document-name AWS-StartPortForwardingSession \
    --parameters "portNumber=$2,localPortNumber=$3"
}
```

| Service | Tunnel command | Open on your laptop |
|---|---|---|
| Windows Remote Desktop | `forward "$WINDOWS_ID" 3389 13389` | RDP client → `127.0.0.1:13389` |
| Wazuh, after installation | `forward "$WAZUH_ID" 443 9443` | `https://localhost:9443` |
| TheHive, after installation | `forward "$THEHIVE_ID" 8443 8443` | `https://localhost:8443` |
| Caldera, after installation | `forward "$THEHIVE_ID" 8888 8888` | `http://localhost:8888` for an HTTP listener |

For RDP, use the local Windows `Administrator` account. In the EC2 console select your Windows instance → **Connect** → **RDP client** → **Get password**, then decrypt with your launch key. Alternatively, decrypt it in the terminal that has the instance IDs, using the `.pem` file from step 4. Either method requires `ec2:GetPasswordData`, and the password is available a few minutes after the first boot. For web access, use the actual listener port and scheme once you install the tool. [AWS Windows RDP guide](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/connect-rdp.html)

**Windows (PowerShell)**

```powershell
aws ec2 get-password-data --instance-id $WINDOWS_ID --priv-launch-key (Join-Path $env:USERPROFILE '.ssh\student01-lab2.pem') --query 'PasswordData' --output text --no-cli-pager
```

**macOS and Linux (Bash or Zsh)**

```sh
aws ec2 get-password-data --instance-id "$WINDOWS_ID" --priv-launch-key "$HOME/.ssh/student01-lab2.pem" --query 'PasswordData' --output text --no-cli-pager
```

## Finish the lab

Keep your local state for subsequent sessions. Four running machines consume eight Standard On-Demand vCPUs. Stopping them between classes preserves the disks and their storage charges.

Once you have exported your work, return to the same `lab2/` directory and [select and verify the same AWS profile](#3-select-and-verify-the-profile) you used to deploy. If your SSO session or temporary credentials expired, refresh them first. After verifying the account and identity, run the same command on Windows, macOS, or Linux.

```sh
terraform destroy
```

Review the destroy plan before typing `yes`. Destruction deletes the lab instances and their root volumes.
