# Security Operations Lab 2

Run Terraform on your laptop to create your own four-machine lab. The default region is Frankfurt (`eu-central-1`). A single `terraform apply` provisions the base operating systems, Session Manager connectivity, **and** the application stack from the [deployment plan](plan.md): Wazuh, TheHive, Caldera, Suricata, Sysmon/SysmonForLinux, and the Wazuh-to-TheHive integration all install themselves through EC2 user data on first boot.

| Role | Operating system | Instance | vCPU / RAM | Encrypted gp3 | Application |
|---|---|---|---|---|---|
| `wazuh` | Ubuntu 24.04 | `t3a.large` | 2 / 8 GiB | 60 GiB | Wazuh all-in-one |
| `thehive` | Ubuntu 24.04 | `t3a.large` | 2 / 8 GiB | 50 GiB | TheHive (Docker Compose) + Caldera |
| `windows` | Windows Server 2022 Full Base (Desktop Experience) | `t3a.medium` | 2 / 4 GiB | 50 GiB | Wazuh agent + Sysmon |
| `linux` | Ubuntu 24.04 | `t3a.medium` | 2 / 4 GiB | 30 GiB | Wazuh agent + Suricata + SysmonForLinux |

All four machines share one subnet in your own VPC, each at a **fixed private IP** (`.10`–`.13`) so the bootstrap scripts can address each other without waiting on AWS-assigned addresses. The shared security group allows all subnet traffic, and the VPC's default network ACL permits it. This is an isolated single-student lab, so guest OS firewalls (`ufw`, Windows Defender Firewall) are left disabled rather than configured — only each service's own listener address (loopback vs. the lab subnet) controls reachability. Auto-assigned public IPv4 addresses and an internet gateway provide outbound connectivity. Laptop access goes through Session Manager. The security group has no internet ingress rules.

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

Create the `lab-student` profile using the access portal URL and SSO region from the course administrator. Sign in with your course credentials, then select your assigned account and role. For the default **client region**, enter `eu-central-1` or the region assigned to your lab. Use `json` for the output format. [AWS SSO setup](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-sso.html)

```sh
aws configure sso --profile lab-student
aws sso login --profile lab-student
```

When your SSO session expires, run `aws sso login --profile lab-student` again.

#### Personal AWS account without SSO

1. In the AWS console, use an IAM user with the lab permissions listed above. If you need an access key, open **IAM → Users**, choose the user, then select **Security credentials → Create access key → Command Line Interface (CLI)**. Save the access key ID and secret access key securely. [AWS IAM user setup](https://docs.aws.amazon.com/cli/latest/userguide/cli-authentication-user.html)
2. Create the `lab-personal` profile. Enter the access key ID and secret access key, your lab region (default `eu-central-1`), and `json` when prompted. [AWS profile and credentials files](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-files.html)

   ```sh
   aws configure --profile lab-personal
   ```

   If your access keys came with a session token, also set `aws_session_token` under `[lab-personal]` in your shared credentials file. The default path is `%USERPROFILE%\.aws\credentials` on Windows and `~/.aws/credentials` on macOS and Linux. When the credentials expire, rerun `aws configure --profile lab-personal` with the new keys and replace the token. Keep credentials outside the project.

### 3. Select and verify the profile

In each terminal you use for the lab, clear any previously exported credentials and set `AWS_PROFILE`. The commands below use `lab-student` for the course account. Substitute `lab-personal` for a personal account. The AWS CLI and Terraform's AWS provider both use the selected profile. [Terraform AWS provider authentication](https://registry.terraform.io/providers/hashicorp/aws/latest/docs#authentication-and-configuration)

**Windows (PowerShell)**

```powershell
Remove-Item Env:AWS_DEFAULT_PROFILE, Env:AWS_ACCESS_KEY_ID, Env:AWS_SECRET_ACCESS_KEY,
    Env:AWS_SESSION_TOKEN, Env:AWS_SECURITY_TOKEN, Env:AWS_ACCESS_KEY, Env:AWS_SECRET_KEY,
    Env:AWS_ROLE_ARN, Env:AWS_WEB_IDENTITY_TOKEN_FILE -ErrorAction SilentlyContinue
$env:AWS_PROFILE = 'lab-student'
aws sts get-caller-identity --output table --no-cli-pager
```

**macOS and Linux (Bash or Zsh)**

```sh
unset AWS_DEFAULT_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN \
  AWS_SECURITY_TOKEN AWS_ACCESS_KEY AWS_SECRET_KEY AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE
export AWS_PROFILE=lab-student
aws sts get-caller-identity --output table --no-cli-pager
```

Check that `Account` and `Arn` match the AWS account and identity you intend to use before running Terraform. Keep using this terminal for Terraform commands. Repeat this step in any new terminal.

Then check your On-Demand vCPU quota in the lab region. The four machines need **8** Standard On-Demand vCPUs, and a new account can have a lower limit. If the reported value is below 8, request an increase in the **Service Quotas** console for *Running On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances* and wait for approval before applying. [AWS service quotas](https://docs.aws.amazon.com/ec2/latest/instancetypes/ec2-instance-quotas.html)

```sh
aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A --query 'Quota.[QuotaName,Value]' --output text --no-cli-pager
```

### 4. Create the Windows EC2 key pair

The Windows instance uses an EC2 **RSA key pair** so you can decrypt its initial `Administrator` password for RDP. Create the key pair in the AWS account you verified in step 3 and the region you plan to deploy to. The examples use `student01-lab` in Frankfurt (`eu-central-1`). You can reuse an existing RSA key pair in that account and region if you have the matching `.pem` file.

EC2 provides the private key only when it creates the key pair. Keep the `.pem` file in a private folder outside this project. [AWS key pair creation guide](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/create-key-pairs.html)

#### AWS console

1. Open the EC2 console in the verified AWS account. Use the region selector to choose **Europe (Frankfurt)** or your chosen deployment region. [EC2 console](https://console.aws.amazon.com/ec2/)
2. In the left menu, go to **Network & Security → Key Pairs → Create key pair**.
3. Enter `student01-lab` or another available **Name**. Choose **RSA** for the key pair type and **.pem** for the private key file format.
4. Choose **Create key pair**. The browser downloads the private key. Move it to a private folder in your home directory, such as `.ssh`, and record the key pair name and region.

#### AWS CLI

Run the commands in the terminal where you selected and verified `AWS_PROFILE`. Change the region and key name at the top of the example if needed. Creating a key pair requires `ec2:CreateKeyPair`. [AWS CLI key pair guide](https://docs.aws.amazon.com/cli/latest/userguide/cli-services-ec2-keypairs.html)

**Windows (PowerShell)**

```powershell
& {
    $region = 'eu-central-1'
    $keyName = 'student01-lab'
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
  key_name=student01-lab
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

The CLI examples save `student01-lab.pem` in the `.ssh` folder in your home directory. For either creation method, you can check the key name and type on the EC2 **Key Pairs** page or run this read-only check with the same name and region. The output should show the key name and `rsa`. [AWS CLI verification reference](https://docs.aws.amazon.com/cli/latest/reference/ec2/describe-key-pairs.html)

```sh
aws ec2 describe-key-pairs --region eu-central-1 --key-names student01-lab --query 'KeyPairs[0].[KeyName,KeyType]' --output text --no-cli-pager
```

### 5. Configure and deploy the lab

From the project root, enter `lab/`. This command works in PowerShell, Bash, and Zsh.

```sh
cd lab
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

`variables.tf` also defines the application side, all with working defaults, so
`terraform.tfvars` does not need to set them: `app_versions` pins Wazuh, TheHive,
Cassandra, Elasticsearch, nginx, Caldera and `thehive4py`; `wazuh_indexer_heap` and
`wazuh_retention` size the indexer and cap index growth; `wazuh_thehive_integration`
controls which alerts reach TheHive; `thehive_organization` names the lab org and its
accounts; `sysmon_config_urls` points at the two Sysmon profiles. Changing any of these,
or editing a file under `lab/bootstrap/`, changes the rendered user data and — because
`user_data_replace_on_change` is enabled — **replaces the affected instance** on the next
apply. Review a saved plan before applying for exactly this reason.

Run these commands from `lab/` in the terminal where you selected the profile.

```sh
terraform init
terraform validate
terraform plan -out=lab.tfplan
```

Review the plan, including any replacement actions. Apply the saved plan in the same terminal once the changes match what you expect.
The terraform command finishes in 3-5 minuets but the whole deployment and configuration takes about 15-20 minutes.

```sh
terraform apply lab.tfplan
terraform output instances
```

## Connect through Session Manager

In a terminal in `lab/` with the same AWS profile, load your instance IDs. Wait for the four targets to report `Online`. First boot can take a few minutes.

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
function forward {
    param(
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][int]$RemotePort,
        [Parameter(Mandatory)][int]$LocalPort
    )

    $log = Join-Path $env:TEMP "ssm-forward-$LocalPort.log"
    $err = Join-Path $env:TEMP "ssm-forward-$LocalPort.err.log"

    $proc = Start-Process aws -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput $log -RedirectStandardError $err `
        -ArgumentList @(
            'ssm', 'start-session',
            '--target', $Target,
            '--document-name', 'AWS-StartPortForwardingSession',
            '--parameters', "portNumber=$RemotePort,localPortNumber=$LocalPort"
        )

    Write-Host "Started tunnel on local port $LocalPort with PID $($proc.Id) (log: $log)"
}
```

To list background tunnels:
```powershell
Get-Job
```

To terminate the tunnel:
```powershell
Stop-Process -Id <PID>
```

**macOS and Linux (Bash or Zsh)**

```sh
forward() {
  if [[ $# -lt 3 ]]; then
    echo "Usage: forward <instance-id> <remote-port> <local-port>" >&2
    return 1
  fi

  setopt LOCAL_OPTIONS NO_NOTIFY NO_MONITOR

  aws ssm start-session \
    --target "$1" \
    --document-name AWS-StartPortForwardingSession \
    --parameters "portNumber=$2,localPortNumber=$3" \
    < /dev/null > "/tmp/ssm-forward-$3.log" 2>&1 &

  local pid=$!
  echo "Started tunnel on local port $3 with PID $pid (log: /tmp/ssm-forward-$3.log)"
}
```

To list background tunnels:
```sh
jobs -l
```

To terminate the tunnel:
```sh
kill <PID>
```


| Service | Tunnel command | Open on your laptop |
|---|---|---|
| Windows Remote Desktop | `forward "$WINDOWS_ID" 3389 13389` | RDP client → `127.0.0.1:13389` |
| Wazuh dashboard | `forward "$WAZUH_ID" 443 9443` | `https://localhost:9443` |
| TheHive | `forward "$THEHIVE_ID" 8443 8443` | `https://localhost:8443` |
| Caldera | `forward "$THEHIVE_ID" 8889 8889` | `https://localhost:8889` |

Run `terraform output application_urls` for the exact addresses behind each tunnel.

For RDP, use the local Windows `Administrator` account. In the EC2 console select your Windows instance → **Connect** → **RDP client** → **Get password**, then decrypt with your launch key. Alternatively, decrypt it in the terminal that has the instance IDs, using the `.pem` file from step 4. Either method requires `ec2:GetPasswordData`, and the password is available a few minutes after the first boot. For web access, use the actual listener port and scheme once you install the tool. [AWS Windows RDP guide](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/connect-rdp.html)

**Windows (PowerShell)**

```powershell
aws ec2 get-password-data --instance-id $WINDOWS_ID --priv-launch-key (Join-Path $env:USERPROFILE '.ssh\student01-lab.pem') --query 'PasswordData' --output text --no-cli-pager
```

**macOS and Linux (Bash or Zsh)**

```sh
aws ec2 get-password-data --instance-id "$WINDOWS_ID" --priv-launch-key "$HOME/.ssh/student01-lab.pem" --query 'PasswordData' --output text --no-cli-pager
```

## Finish configuring the applications

User data installs every application unattended, but a few steps need a human with a
protected Session Manager shell: nothing that touches credentials is ever written to
Terraform state, EC2 user data, SSM command text, or logs.

### 1. Retrieve generated credentials

Every generated password, organization name, and API key lives only on the host that
created it, under a directory only root/Administrator can read:

| Host | File | Contents |
|---|---|---|
| `wazuh` | `/root/lab-credentials/wazuh-passwords.txt` | Every Wazuh indexer/API account, including `admin` |
| `thehive` | `/root/lab-credentials/thehive.txt` | TheHive org name, student admin/analyst logins and passwords, the Wazuh service account's API key, and the Caldera red/blue team passwords and API keys |

```sh
aws ssm start-session --target "$WAZUH_ID"
sudo cat /root/lab-credentials/credentials.txt
```

### 2. Finish the Wazuh → TheHive integration

TheHive generates its own service API key during provisioning; it never crosses the
subnet or touches a command line. Paste it into the Wazuh manager over a protected
session instead:

```sh
aws ssm start-session --target "$THEHIVE_ID"
sudo cat /root/lab-credentials/thehive.txt   # copy the thehive_wazuh_service_apikey value

aws ssm start-session --target "$WAZUH_ID"
sudo lab-thehive-apikey                      # paste the key when prompted; it is not echoed
```

The helper restarts `wazuh-manager` and prints where to watch the result:
`/var/ossec/logs/integrations.log` on `wazuh`. Trigger a qualifying alert (see the
plan's [acceptance checklist](plan.md#6-later-application-acceptance)) and confirm one
matching alert appears in TheHive.

### 3. Request and activate TheHive's Community license (optional)

By default the installed TheHive instance used in the lab gets platinum license which operational for 15 days. If more days are required and redeployment is not possible, the free community license has to be requested and applied as per details below.

This step cannot be automated: StrangeBee issues academic Community licenses through an
external, approval-based request process. Open the TheHive dashboard, go to the license
page, and follow the [Community license request guide](https://docs.strangebee.com/thehive/installation/licenses/request-a-community-license/)
before creating more than the trial's user limit.

### 4. Run the pilot checks

- **Windows event marker:** `C:\lab\New-labMarkerEvent.ps1` writes the test Application
  event the plan's acceptance checklist asks for; the Wazuh manager's local rule `100210`
  matches it.
- **Suricata:** Login to the Linux machine and execute `curl -A "BlackSun" http://testmynids.org/uid/index.html`. After that execute `sudo cat /var/log/suricata/eve.json | jq 'select(.event_type=="alert")'` to see the alert for the prohibited user-agent.
- **Caldera:** reachable over HTTPS (self-signed certificate) from any lab machine at `https://10.72.0.11:8889` (use your `thehive` private IP), or from your laptop with `forward "$THEHIVE_ID" 8889 8889`. Sign in with the red or blue
  credentials from `thehive.txt` above.

## Finish the lab

Keep your local state for subsequent sessions. Four running machines consume eight Standard On-Demand vCPUs. Stopping them between classes preserves the disks and their storage charges.

Once you have exported your work, return to the same `lab/` directory and [select and verify the same AWS profile](#3-select-and-verify-the-profile) you used to deploy. If your SSO session or temporary credentials expired, refresh them first. After verifying the account and identity, run the same command on Windows, macOS, or Linux.

```sh
terraform destroy
```

Review the destroy plan before typing `yes`. Destruction deletes the lab instances and their root volumes.


## Debugging

First boot plus application install takes roughly 10–15 minutes on `linux` and
`windows`, and 15–25 minutes on `wazuh` and `thehive` (Cassandra/Elasticsearch startup
and, on `thehive`, the one-time Caldera front-end build dominate). Each host writes a
plain-text progress log you can tail from a Session Manager shell.

```sh
aws ssm start-session --target "$WAZUH_ID"
# then, inside the session:
sudo tail -f /var/log/lab-bootstrap.log       # live progress
cat /opt/lab/inventory.txt                     # versions, heaps, retention, URLs
```

The same two files exist on `thehive` and `linux`. On `windows`, open a PowerShell
session and run `Get-Content C:\lab\bootstrap.log -Tail 40 -Wait` or
`Get-Content C:\lab\inventory.txt`. Bootstrap is done once `/opt/lab/bootstrap.done`
(or `C:\lab\bootstrap.done`) exists; the Windows host also reboots once at the end to
apply its hostname and firewall changes.