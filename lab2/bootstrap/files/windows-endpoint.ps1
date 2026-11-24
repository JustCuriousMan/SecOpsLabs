# Windows endpoint: Wazuh agent, Sysmon (SwiftOnSecurity config), and a test-event helper.
# Rendered and invoked by the Terraform user data template as <powershell>...</powershell>.
# Expects /opt/lab2/lab.env-equivalent values already set as $Lab* variables above this
# file's content when the template concatenates them; see windows-bootstrap.ps1.tftpl.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$Lab2Dir = 'C:\lab2'
$Lab2Marker = Join-Path $Lab2Dir 'bootstrap.done'
$Lab2Inventory = Join-Path $Lab2Dir 'inventory.txt'
$OssecConf = 'C:\Program Files (x86)\ossec-agent\ossec.conf'

New-Item -ItemType Directory -Path $Lab2Dir -Force | Out-Null
Start-Transcript -Path (Join-Path $Lab2Dir 'bootstrap.log') -Append | Out-Null

function Write-Lab2Log {
    param([string]$Message)
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    Write-Output "[lab2 $stamp] $Message"
}

function Write-Lab2Record {
    param([string]$Message)
    Add-Content -Path $Lab2Inventory -Value $Message
    Write-Lab2Log $Message
}

function Write-Lab2Die {
    param([string]$Message)
    Write-Lab2Log "FAILED: $Message"
    Stop-Transcript | Out-Null
    exit 1
}

function Invoke-Lab2Retry {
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
            Write-Lab2Log "attempt $attempt failed ($($_.Exception.Message)), retrying in ${DelaySeconds}s"
            Start-Sleep -Seconds $DelaySeconds
        }
    }
}

# Mirrors the Linux agent_collect_log helper: adds a <localfile> block only if the exact
# location is not already present, so neither a rerun nor a vendor default collects the
# same channel twice.
function Add-Lab2EventChannel {
    param([string]$Channel)

    $content = Get-Content -Path $OssecConf -Raw
    if ($content -match [regex]::Escape("<location>$Channel</location>")) {
        Write-Lab2Log "already collecting $Channel"
        return
    }

    $block = "  <localfile>`r`n    <log_format>eventchannel</log_format>`r`n    <location>$Channel</location>`r`n  </localfile>`r`n"
    $marker = '</ossec_config>'
    $index = $content.LastIndexOf($marker)
    if ($index -lt 0) {
        Write-Lab2Die "could not find $marker in $OssecConf"
    }
    $updated = $content.Substring(0, $index) + $block + $content.Substring($index)
    Set-Content -Path $OssecConf -Value $updated -NoNewline
    Write-Lab2Record "collecting $Channel as eventchannel"
}

# Logs whether the installer's own default template already covers a channel, instead
# of blindly adding it: the Wazuh Windows agent ships Security, System and Application
# as defaults, and adding them again would collect every one of those events twice.
function Confirm-Lab2DefaultChannel {
    param([string]$Channel)

    $content = Get-Content -Path $OssecConf -Raw
    if ($content -match [regex]::Escape("<location>$Channel</location>")) {
        Write-Lab2Record "$Channel already collected by the agent's default configuration"
    } else {
        Write-Lab2Log "$Channel missing from the agent defaults, adding it"
        Add-Lab2EventChannel -Channel $Channel
    }
}

if (Test-Path $Lab2Marker) {
    Write-Lab2Log 'bootstrap already completed, nothing to do'
    Stop-Transcript | Out-Null
    exit 0
}

Write-Lab2Log "configuring the $LabName Windows endpoint"

# Applies on the next restart, which happens once at the end of this script. The Wazuh
# agent name below is passed explicitly as an MSI property, so enrollment does not
# depend on the rename having taken live effect yet.
try {
    Rename-Computer -NewName $LabHostname -Force -ErrorAction Stop
    Write-Lab2Record "hostname: $LabHostname (applies after the pending restart)"
} catch {
    Write-Lab2Log "WARNING: could not rename the computer: $($_.Exception.Message)"
}

# This is an isolated test lab: the shared AWS security group already allows every
# protocol and port within the lab subnet, so the Windows firewall stays off too.
try {
    Set-NetFirewallProfile -Profile Domain, Public, Private -Enabled False
    Write-Lab2Record 'windows firewall: disabled on all profiles'
} catch {
    Write-Lab2Log "WARNING: could not disable the Windows firewall: $($_.Exception.Message)"
}

function Install-Lab2WazuhAgent {
    $msiPath = Join-Path $Lab2Dir 'wazuh-agent.msi'
    $msiUrl = "https://packages.wazuh.com/4.x/windows/wazuh-agent-$WazuhVersion-1.msi"

    Invoke-Lab2Retry -Attempts 5 -DelaySeconds 20 -Action {
        Invoke-WebRequest -Uri $msiUrl -OutFile $msiPath -UseBasicParsing
    }

    $logPath = Join-Path $Lab2Dir 'wazuh-agent-install.log'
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
        Write-Lab2Die "wazuh-agent MSI install exited with code $($process.ExitCode), see $logPath"
    }

    Set-Service -Name WazuhSvc -StartupType Automatic
    Start-Service -Name WazuhSvc
    Write-Lab2Record "wazuh-agent $WazuhVersion enrolls as $WazuhAgentName against $WazuhManagerIp"
}

function Install-Lab2Sysmon {
    $sysmonDir = Join-Path $Lab2Dir 'sysmon'
    New-Item -ItemType Directory -Path $sysmonDir -Force | Out-Null
    $zipPath = Join-Path $sysmonDir 'Sysmon.zip'
    $configPath = Join-Path $sysmonDir 'sysmonconfig-windows.xml'

    Invoke-Lab2Retry -Attempts 5 -DelaySeconds 15 -Action {
        Invoke-WebRequest -Uri 'https://download.sysinternals.com/files/Sysmon.zip' -OutFile $zipPath -UseBasicParsing
    }
    Expand-Archive -Path $zipPath -DestinationPath $sysmonDir -Force

    Invoke-Lab2Retry -Attempts 5 -DelaySeconds 15 -Action {
        Invoke-WebRequest -Uri $SysmonConfigUrl -OutFile $configPath -UseBasicParsing
    }

    $sysmonExe = Join-Path $sysmonDir 'Sysmon64.exe'
    if (-not (Test-Path $sysmonExe)) {
        $sysmonExe = Join-Path $sysmonDir 'Sysmon.exe'
    }

    if (Get-Service -Name Sysmon64 -ErrorAction SilentlyContinue) {
        & $sysmonExe '-c' $configPath | Out-Null
        Write-Lab2Log 'sysmon already installed, updated its configuration'
    } else {
        & $sysmonExe '-accepteula' '-i' $configPath | Out-Null
    }

    $version = (Get-Item $sysmonExe).VersionInfo.ProductVersion
    Write-Lab2Record "sysmon: version $version with $SysmonConfigUrl (SwiftOnSecurity profile)"
}

# Registers a dedicated event source once so the pilot test in the plan (generate a
# uniquely marked Application event and confirm it reaches Wazuh) has something to fire
# against without needing administrator rights at test time.
function Install-Lab2MarkerHelper {
    if (-not [System.Diagnostics.EventLog]::SourceExists('Lab2Marker')) {
        New-EventLog -LogName Application -Source Lab2Marker
        Write-Lab2Record "registered event source Lab2Marker in the Application log"
    } else {
        Write-Lab2Log 'event source Lab2Marker already registered'
    }

    $helperPath = Join-Path $Lab2Dir 'New-Lab2MarkerEvent.ps1'
    @'
# Run as Administrator to fire the lab's pilot test event. The Wazuh manager's local
# rule 100210 matches this exact provider name and event ID.
param([string]$Note = "lab2 pilot marker")
Write-EventLog -LogName Application -Source Lab2Marker -EventId 1000 -EntryType Information -Message $Note
Write-Output "Wrote EventID 1000 from source Lab2Marker to the Application log."
'@ | Set-Content -Path $helperPath
    Write-Lab2Record "pilot test helper: $helperPath (writes the Lab2Marker marker event)"
}

Install-Lab2WazuhAgent

Confirm-Lab2DefaultChannel -Channel 'Security'
Confirm-Lab2DefaultChannel -Channel 'System'
Confirm-Lab2DefaultChannel -Channel 'Application'

Install-Lab2Sysmon
Add-Lab2EventChannel -Channel 'Microsoft-Windows-Sysmon/Operational'

Install-Lab2MarkerHelper

Restart-Service -Name WazuhSvc

Write-Lab2Record "bootstrap finished at $((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))"
New-Item -ItemType File -Path $Lab2Marker -Force | Out-Null

Stop-Transcript | Out-Null
Restart-Computer -Force
