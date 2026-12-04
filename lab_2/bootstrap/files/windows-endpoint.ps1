# Windows endpoint: Wazuh agent, Sysmon (SwiftOnSecurity config), and a test-event helper.
# Rendered and invoked by the Terraform user data template as <powershell>...</powershell>.
# Expects /opt/lab/lab.env-equivalent values already set as $Lab* variables above this
# file's content when the template concatenates them; see windows-bootstrap.ps1.tftpl.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$labDir = 'C:\lab'
$labMarker = Join-Path $labDir 'bootstrap.done'
$labInventory = Join-Path $labDir 'inventory.txt'
$OssecConf = 'C:\Program Files (x86)\ossec-agent\ossec.conf'

New-Item -ItemType Directory -Path $labDir -Force | Out-Null
Start-Transcript -Path (Join-Path $labDir 'bootstrap.log') -Append | Out-Null

function Write-labLog {
    param([string]$Message)
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    Write-Output "[lab $stamp] $Message"
}

function Write-labRecord {
    param([string]$Message)
    Add-Content -Path $labInventory -Value $Message
    Write-labLog $Message
}

function Write-labDie {
    param([string]$Message)
    Write-labLog "FAILED: $Message"
    Stop-Transcript | Out-Null
    exit 1
}

function Invoke-labRetry {
    param(
        [int]$Attempts,
        [int]$DelaySeconds,
        [scriptblock]$Action
    )
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            return & $Action
        } catch {
            if ($attempt -ge $Attempts) {
                throw
            }
            Write-labLog "attempt $attempt failed ($($_.Exception.Message)), retrying in ${DelaySeconds}s"
            Start-Sleep -Seconds $DelaySeconds
        }
    }
}

# Mirrors the Linux agent_collect_log helper: adds a <localfile> block only if the exact
# location is not already present, so neither a rerun nor a vendor default collects the
# same channel twice.
function Add-labEventChannel {
    param([string]$Channel)

    $content = Get-Content -Path $OssecConf -Raw
    if ($content -match [regex]::Escape("<location>$Channel</location>")) {
        Write-labLog "already collecting $Channel"
        return
    }

    $block = "  <localfile>`r`n    <log_format>eventchannel</log_format>`r`n    <location>$Channel</location>`r`n  </localfile>`r`n"
    $marker = '</ossec_config>'
    $index = $content.LastIndexOf($marker)
    if ($index -lt 0) {
        Write-labDie "could not find $marker in $OssecConf"
    }
    $updated = $content.Substring(0, $index) + $block + $content.Substring($index)
    Set-Content -Path $OssecConf -Value $updated -NoNewline
    Write-labRecord "collecting $Channel as eventchannel"
}

# Logs whether the installer's own default template already covers a channel, instead
# of blindly adding it: the Wazuh Windows agent ships Security, System and Application
# as defaults, and adding them again would collect every one of those events twice.
function Confirm-labDefaultChannel {
    param([string]$Channel)

    $content = Get-Content -Path $OssecConf -Raw
    if ($content -match [regex]::Escape("<location>$Channel</location>")) {
        Write-labRecord "$Channel already collected by the agent's default configuration"
    } else {
        Write-labLog "$Channel missing from the agent defaults, adding it"
        Add-labEventChannel -Channel $Channel
    }
}

if (Test-Path $labMarker) {
    Write-labLog 'bootstrap already completed, nothing to do'
    Stop-Transcript | Out-Null
    exit 0
}

Write-labLog "configuring the $LabName Windows endpoint"

# Applies on the next restart, which happens once at the end of this script. The Wazuh
# agent name below is passed explicitly as an MSI property, so enrollment does not
# depend on the rename having taken live effect yet.
try {
    Rename-Computer -NewName $LabHostname -Force -ErrorAction Stop
    Write-labRecord "hostname: $LabHostname (applies after the pending restart)"
} catch {
    Write-labLog "WARNING: could not rename the computer: $($_.Exception.Message)"
}

# This is an isolated test lab: the shared AWS security group already allows every
# protocol and port within the lab subnet, so the Windows firewall stays off too.
try {
    Set-NetFirewallProfile -Profile Domain, Public, Private -Enabled False
    Write-labRecord 'windows firewall: disabled on all profiles'
} catch {
    Write-labLog "WARNING: could not disable the Windows firewall: $($_.Exception.Message)"
}

function Install-labWazuhAgent {
    $msiPath = Join-Path $labDir 'wazuh-agent.msi'
    $msiUrl = "https://packages.wazuh.com/4.x/windows/wazuh-agent-$WazuhVersion-1.msi"

    Invoke-labRetry -Attempts 5 -DelaySeconds 20 -Action {
        Invoke-WebRequest -Uri $msiUrl -OutFile $msiPath -UseBasicParsing
    }

    $logPath = Join-Path $labDir 'wazuh-agent-install.log'
    $arguments = @(
        '/i', "`"$msiPath`"",
        '/q', '/norestart',
        "WAZUH_MANAGER=`"$WazuhManagerIp`"",
        "WAZUH_REGISTRATION_SERVER=`"$WazuhManagerIp`"",
        "WAZUH_AGENT_NAME=`"$WazuhAgentName`"",
        '/l*v', "`"$logPath`""
    )
    $process = Start-Process -FilePath msiexec.exe -ArgumentList $arguments -Wait -PassThru
    if ($process.ExitCode -ne 0) {
        Write-labDie "wazuh-agent MSI install exited with code $($process.ExitCode), see $logPath"
    }

    Set-Service -Name WazuhSvc -StartupType Automatic
    Start-Service -Name WazuhSvc
    Write-labRecord "wazuh-agent $WazuhVersion enrolls as $WazuhAgentName against $WazuhManagerIp"
}

function Install-labSysmon {
    $sysmonDir = Join-Path $labDir 'sysmon'
    New-Item -ItemType Directory -Path $sysmonDir -Force | Out-Null
    $zipPath = Join-Path $sysmonDir 'Sysmon.zip'
    $configPath = Join-Path $sysmonDir 'sysmonconfig-windows.xml'

    Invoke-labRetry -Attempts 5 -DelaySeconds 15 -Action {
        Invoke-WebRequest -Uri 'https://download.sysinternals.com/files/Sysmon.zip' -OutFile $zipPath -UseBasicParsing
    }
    Expand-Archive -Path $zipPath -DestinationPath $sysmonDir -Force

    Invoke-labRetry -Attempts 5 -DelaySeconds 15 -Action {
        Invoke-WebRequest -Uri $SysmonConfigUrl -OutFile $configPath -UseBasicParsing
    }

    $sysmonExe = Join-Path $sysmonDir 'Sysmon64.exe'
    if (-not (Test-Path $sysmonExe)) {
        $sysmonExe = Join-Path $sysmonDir 'Sysmon.exe'
    }

    if (Get-Service -Name Sysmon64 -ErrorAction SilentlyContinue) {
        & $sysmonExe '-c' $configPath | Out-Null
        Write-labLog 'sysmon already installed, updated its configuration'
    } else {
        & $sysmonExe '-accepteula' '-i' $configPath | Out-Null
    }

    $version = (Get-Item $sysmonExe).VersionInfo.ProductVersion
    Write-labRecord "sysmon: version $version with $SysmonConfigUrl (SwiftOnSecurity profile)"
}

# Registers a dedicated event source once so the pilot test in the plan (generate a
# uniquely marked Application event and confirm it reaches Wazuh) has something to fire
# against without needing administrator rights at test time.
function Install-labMarkerHelper {
    if (-not [System.Diagnostics.EventLog]::SourceExists('labMarker')) {
        New-EventLog -LogName Application -Source labMarker
        Write-labRecord "registered event source labMarker in the Application log"
    } else {
        Write-labLog 'event source labMarker already registered'
    }

    $helperPath = Join-Path $labDir 'New-labMarkerEvent.ps1'
    @'
# Run as Administrator to fire the lab's pilot test event. The Wazuh manager's local
# rule 100210 matches this exact provider name and event ID.
param([string]$Note = "lab pilot marker")
Write-EventLog -LogName Application -Source labMarker -EventId 1000 -EntryType Information -Message $Note
Write-Output "Wrote EventID 1000 from source labMarker to the Application log."
'@ | Set-Content -Path $helperPath
    Write-labRecord "pilot test helper: $helperPath (writes the labMarker marker event)"
}

# Vulnerability Detection matches the inventory that Syscollector reports, so the module
# must be on and must send packages and hotfixes. A short interval keeps the first scan
# within a classroom session; the shipped default is one hour.
function Enable-labSyscollector {
    $content = Get-Content -Path $OssecConf -Raw
    $pattern = '(?s)<wodle name="syscollector">.*?</wodle>'
    $match = [regex]::Match($content, $pattern)
    if (-not $match.Success) {
        Write-labDie "no syscollector block in $OssecConf"
    }

    # Comments are dropped first so a commented-out element cannot be mistaken for a real one.
    $block = [regex]::Replace($match.Value, '(?s)<!--.*?-->', '')
    $block = $block -replace '<disabled>\s*yes\s*</disabled>', '<disabled>no</disabled>'
    $block = $block -replace '<interval>[^<]*</interval>', '<interval>10m</interval>'
    $block = $block -replace '<scan_on_start>[^<]*</scan_on_start>', '<scan_on_start>yes</scan_on_start>'
    foreach ($item in 'os', 'packages', 'hotfixes') {
        if ($block -match "<$item>") {
            $block = $block -replace "<$item>[^<]*</$item>", "<$item>yes</$item>"
        } else {
            $block = $block -replace '(<wodle name="syscollector">)', "`$1`r`n    <$item>yes</$item>"
        }
    }

    $updated = $content.Substring(0, $match.Index) + $block + $content.Substring($match.Index + $match.Length)
    Set-Content -Path $OssecConf -Value $updated -NoNewline

    $verify = [regex]::Match((Get-Content -Path $OssecConf -Raw), $pattern).Value
    foreach ($item in 'packages', 'hotfixes') {
        if ($verify -notmatch "<$item>yes</$item>") {
            Write-labDie "syscollector <$item>yes</$item> missing from $OssecConf after update"
        }
    }
    Write-labRecord 'syscollector: packages and hotfixes inventory every 10m (vulnerability detection input)'
}

Install-labWazuhAgent
Enable-labSyscollector

Confirm-labDefaultChannel -Channel 'Security'
Confirm-labDefaultChannel -Channel 'System'
Confirm-labDefaultChannel -Channel 'Application'

Install-labSysmon
Add-labEventChannel -Channel 'Microsoft-Windows-Sysmon/Operational'

Install-labMarkerHelper

Restart-Service -Name WazuhSvc

Write-labRecord "bootstrap finished at $((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))"
New-Item -ItemType File -Path $labMarker -Force | Out-Null

Stop-Transcript | Out-Null
Restart-Computer -Force
