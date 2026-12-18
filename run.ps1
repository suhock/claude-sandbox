[CmdletBinding()]
param(
    [string]$WorkDir = (Get-Location).Path,
    [int]$SshPort = 0,
    [string]$Environment,
    [switch]$Start,
    [switch]$Rebuild,
    [switch]$Restart,
    [switch]$CopySshKeys,
    [switch]$Connect,
    [switch]$Picker,
    [switch]$AddFirewallRule,
    [switch]$UpdateClaude,
    [string[]]$AllowDomain = @(),
    [switch]$ListDomains,
    [string[]]$Mount = @(),
    [string[]]$RemoveMount = @(),
    [switch]$ListMounts,
    [string[]]$Network = @(),
    [string[]]$RemoveNetwork = @(),
    [switch]$ListNetworks,
    [string[]]$Launcher = @(),
    [string[]]$RemoveLauncher = @(),
    [switch]$ListLaunchers,
    [string]$AddAccount,
    [string[]]$RemoveAccount = @(),
    [switch]$ListAccounts,
    [switch]$SandboxDev,
    [switch]$NoCache
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# Absolute before anything hashes it, or a relative -WorkDir names a different instance
$WorkDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkDir)

# Sandbox config directory (shared across all instances)
$SandboxDir = Join-Path $env:USERPROFILE ".claude-sandbox"

if (-not (Test-Path $SandboxDir)) {
    New-Item -ItemType Directory -Force -Path $SandboxDir | Out-Null
}

$AuthorizedKeysFile = Join-Path $SandboxDir "authorized_keys"

# Container paths the sandbox itself mounts; -Mount must not shadow them.
# /workspace is deliberately absent - it is an ordinary mount, seeded from -WorkDir.
$ReservedMountTargets = @(
    "/home/claude", "/home/claude/.claude", "/home/claude/.claude.json",
    "/host-ssh-keys", "/host-ssh-keys/authorized_keys",
    "/etc/ssh/keys", "/opt/sandbox", "/opt/sandbox/accounts", "/init.sh", "/entrypoint.sh"
)

# Set when -Mount/-RemoveMount actually changed the set, so a running sandbox is recreated
$MountsChanged = $false

# Set when -Network/-RemoveNetwork changed the set, so a running stack is restarted
$NetworksChanged = $false

# Menu keys handed out to launchers that do not pin one. 'b' is the Bash entry.
$LauncherKeyPool = @('1','2','3','4','5','6','7','8','9') +
    ([char[]]'acdefghijklmnopqrstuvwxyz' | ForEach-Object { [string]$_ })

# The list of valid values for -Environment
$ValidEnvironments = Get-ChildItem -Directory (Join-Path $PSScriptRoot "environments") | ForEach-Object { $_.Name }

# --- Functions ---

function Main {
    $ExclusiveFlags = @(@($Start, $Rebuild, $Restart, $Connect, $Picker, $CopySshKeys, $AddFirewallRule, $UpdateClaude, ($AllowDomain.Count -gt 0), $ListDomains, $ListMounts, $ListNetworks, $ListLaunchers, [bool]$AddAccount, ($RemoveAccount.Count -gt 0), $ListAccounts) | Where-Object { $_ })
    $NonBuildAction = ($Connect -or $Picker -or $CopySshKeys -or $AddFirewallRule -or $UpdateClaude -or $ListDomains -or $ListMounts -or $ListNetworks -or $ListLaunchers -or $AllowDomain.Count -gt 0 -or $AddAccount -or $RemoveAccount.Count -gt 0 -or $ListAccounts)

    if ($SandboxDev -and $NonBuildAction -and -not $Picker) {
        Write-Error "-SandboxDev can only be used with -Start, -Rebuild, -Restart, or -Picker"
        exit 1
    }

    if ($ExclusiveFlags.Count -gt 1) {
        Write-Error "Only one of -Start, -Rebuild, -Restart, -Connect, -Picker, -CopySshKeys, -AddFirewallRule, -UpdateClaude, -AllowDomain, -ListDomains, -ListMounts, -ListNetworks, -ListLaunchers, -AddAccount, -RemoveAccount, -ListAccounts can be specified"
        exit 1
    }

    if (($Mount.Count -gt 0 -or $RemoveMount.Count -gt 0) -and $NonBuildAction) {
        Write-Error "-Mount/-RemoveMount can only be used with -Start, -Rebuild, or -Restart"
        exit 1
    }

    if (($Network.Count -gt 0 -or $RemoveNetwork.Count -gt 0) -and $NonBuildAction) {
        Write-Error "-Network/-RemoveNetwork can only be used with -Start, -Rebuild, or -Restart"
        exit 1
    }

    if (($Launcher.Count -gt 0 -or $RemoveLauncher.Count -gt 0) -and $NonBuildAction) {
        Write-Error "-Launcher/-RemoveLauncher can only be used with -Start, -Rebuild, or -Restart"
        exit 1
    }

    # Reject bad specs before any state directory or port is claimed
    foreach ($spec in $Mount) { ConvertTo-Mount $spec | Out-Null }
    foreach ($spec in $Launcher) { ConvertTo-Launcher $spec | Out-Null }
    if ($AddAccount -and -not (Test-AccountName $AddAccount)) { exit 1 }
    foreach ($spec in @($Network) + @($RemoveNetwork)) { ConvertTo-Network $spec | Out-Null }
    foreach ($spec in $Network) {
        if (-not (Test-DockerNetwork (ConvertTo-Network $spec))) {
            Write-Error "No such Docker network: $spec"
            exit 1
        }
    }

    if ($NoCache -and -not $Rebuild) {
        Write-Error "-NoCache can only be used with -Rebuild"
        exit 1
    }

    if ($CopySshKeys) {
        exit (Invoke-CopySshKeys)
    }

    if ($Picker) {
        Invoke-Picker
        return
    }

    if (-not $Environment) {
        Resolve-Environment
    }

    if (-not $Environment) {
        Write-Host ""
        Write-Host "No sandbox exists for $WorkDir yet; specify one with -Environment <name>"
        Show-Usage
        exit 0
    }

    if ($Environment -notin $ValidEnvironments) {
        Write-Error ""
        Write-Error "Unknown environment: $Environment. Valid options: $($ValidEnvironments -join ', ')"
        Write-Error ""
        exit 1
    }

    if ($AddFirewallRule) {
        exit (Invoke-AddFirewallRule)
    }

    if ($UpdateClaude) {
        Invoke-UpdateClaude
        return
    }

    if ($AllowDomain.Count -gt 0) {
        exit (Invoke-GatewayDomains (@("allow-domain") + $AllowDomain))
    }

    if ($ListDomains) {
        exit (Invoke-GatewayDomains @("allow-domain", "--list"))
    }

    if ($ListMounts) {
        Show-Mounts (Get-InstanceName $Environment)
        return
    }

    if ($ListNetworks) {
        Show-Networks (Get-InstanceName $Environment)
        return
    }

    if ($ListLaunchers) {
        Show-Launchers (Get-InstanceName $Environment)
        return
    }

    if ($AddAccount) {
        Invoke-AddAccount $AddAccount
        return
    }

    if ($RemoveAccount.Count -gt 0) {
        Remove-Accounts (Get-InstanceName $Environment)
        return
    }

    if ($ListAccounts) {
        Show-Accounts (Get-InstanceName $Environment)
        return
    }

    if ($Connect) {
        Invoke-Connect
    } elseif ($Restart) {
        Invoke-Restart
    } elseif ($Rebuild) {
        Invoke-Rebuild
    } else {  # -Start or default
        Invoke-Start
    }
}

function Show-Usage {
    Write-Host ""
    Write-Host "Usage:"
    Write-Host "  claude-sandbox [-Start] [-Environment <name>] [-WorkDir <path>]"
    Write-Host "                 [-SshPort <port>] [-Mount <spec>[,<spec>...]]"
    Write-Host "  claude-sandbox -Restart [-Environment <name>] [-WorkDir <path>]"
    Write-Host "                 [-SshPort <port>]"
    Write-Host "  claude-sandbox -Rebuild [-NoCache] [-Environment <name>] [-WorkDir <path>]"
    Write-Host "                 [-SshPort <port>]"
    Write-Host "  claude-sandbox -Connect [-Environment <name>]"
    Write-Host "  claude-sandbox -UpdateClaude [-Environment <name>]"
    Write-Host "  claude-sandbox -AllowDomain <domain>[,<domain>...] [-Environment <name>]"
    Write-Host "  claude-sandbox -ListDomains [-Environment <name>]"
    Write-Host "  claude-sandbox -RemoveMount <container-path>[,<path>...] [-Environment <name>]"
    Write-Host "  claude-sandbox -ListMounts [-Environment <name>]"
    Write-Host "  claude-sandbox -Network <name>[,<name>...] [-Environment <name>]"
    Write-Host "  claude-sandbox -RemoveNetwork <name>[,<name>...] [-Environment <name>]"
    Write-Host "  claude-sandbox -ListNetworks [-Environment <name>]"
    Write-Host "  claude-sandbox -Launcher <spec>[,<spec>...] [-Environment <name>]"
    Write-Host "  claude-sandbox -RemoveLauncher <label>[,<label>...] [-Environment <name>]"
    Write-Host "  claude-sandbox -ListLaunchers [-Environment <name>]"
    Write-Host "  claude-sandbox -AddAccount <name> [-Environment <name>]"
    Write-Host "  claude-sandbox -RemoveAccount <name>[,<name>...] [-Environment <name>]"
    Write-Host "  claude-sandbox -ListAccounts [-Environment <name>]"
    Write-Host "  claude-sandbox -Picker"
    Write-Host "  claude-sandbox -CopySshKeys"
    Write-Host "  claude-sandbox -AddFirewallRule [-Environment <name>]"
    Write-Host ""
    Write-Host "Environments: $($ValidEnvironments -join ', ')"
    Write-Host ""
    Write-Host "Commands (default: -Start):"
    Write-Host "  -Start            Start the sandbox (build if necessary)"
    Write-Host "  -Restart          Stop and restart the container"
    Write-Host "  -Rebuild          Force rebuild the container image"
    Write-Host "  -NoCache          With -Rebuild, build without using the Docker layer cache"
    Write-Host "  -Connect          SSH into the container"
    Write-Host "  -UpdateClaude     Update Claude Code in the persistent home volume (no rebuild)"
    Write-Host "  -AllowDomain      Allow domains or IPv4 addresses through the gateway now (no rebuild, persists)"
    Write-Host "  -ListDomains      List the domains the gateway currently allows"
    Write-Host "  -ListMounts       List the directories mounted into the sandbox"
    Write-Host "  -ListNetworks     List the external Docker networks the gateway is attached to"
    Write-Host "  -ListLaunchers    List the tmux status bar launch targets"
    Write-Host "  -AddAccount       Add a Claude account to launch under (claude setup-token)"
    Write-Host "  -RemoveAccount    Remove an account by name"
    Write-Host "  -ListAccounts     List the accounts Claude can be launched under"
    Write-Host "  -Picker           Open the native sandbox picker (interactive menu)"
    Write-Host "  -CopySshKeys      Populate ~/.claude-sandbox/authorized_keys from ~/.ssh"
    Write-Host "  -AddFirewallRule  Open the SSH port in Windows Firewall (requests UAC)"
    Write-Host ""
    Write-Host "Options:"
    Write-Host "  -Environment  Runtime environment (inferred if only one exists for directory)"
    Write-Host "  -WorkDir       Workspace directory, mounted at /workspace on first launch"
    Write-Host "                (default: current directory)"
    Write-Host "  -SshPort      SSH port (default: auto-assigned)"
    Write-Host "  -Mount        Directory to mount: <host-path>:<container-path>[:ro]"
    Write-Host "                (a \\wsl.localhost\<distro>\<path> host path mounts natively from WSL)"
    Write-Host "  -RemoveMount  Drop a mount by its container path (including /workspace)"
    Write-Host "  -Network      External Docker network to attach the gateway to, by name"
    Write-Host "  -RemoveNetwork  Detach the gateway from a network by name"
    Write-Host "  -Launcher     Status bar launch target: <label>=<container-path>[:key=<k>]"
    Write-Host "                (defaults to one per mount)"
    Write-Host "  -RemoveLauncher  Drop a launch target by its label"
    Write-Host ""
}

function Get-InstanceName([string]$Env) {
    $NormalizedWorkDir = $WorkDir.TrimEnd('\', '/').Replace('\', '/').ToLower()
    $WorkDirName = Split-Path $NormalizedWorkDir -Leaf

    $hash = [System.BitConverter]::ToString(
        [System.Security.Cryptography.SHA256]::Create().ComputeHash(
            [System.Text.Encoding]::UTF8.GetBytes("${NormalizedWorkDir}:${Env}")
        )
    ).Replace('-', '').Substring(0, 8).ToLower()

    # Compose project names allow only [a-z0-9_-], so slug the basename. The hash
    # is over the raw path, so names that collapse together (foo.git / foo-git)
    # still get distinct instances.
    $slug = ($WorkDirName -creplace '[^a-z0-9_-]+', '-').Trim('-')
    if (-not $slug) { $slug = 'workspace' }

    "$slug-$Env-$hash"
}

function Get-ReservedPorts {
    if (-not (Test-Path $SandboxDir)) { return @() }
    Get-ChildItem $SandboxDir -Directory | ForEach-Object {
        $cfg = Join-Path $_.FullName ".claude-sandbox.json"
        if (Test-Path $cfg) {
            $parsed = Get-Content $cfg -Raw | ConvertFrom-Json
            if ($parsed -and $parsed.port) { [int]$parsed.port }
        }
    }
}

function Find-AvailablePort {
    $UsedPorts = @(netstat -an | Select-String 'LISTENING' | ForEach-Object {
        if ($_ -match ':(\d+)\s') { [int]$Matches[1] }
    })
    # A stopped sandbox owns its port without listening on it, so honour every
    # port already persisted in the state dirs too.
    $UsedPorts += @(Get-ReservedPorts)
    for ($p = 22001; $p -le 22999; $p++) {
        if ($p -notin $UsedPorts) { return $p }
    }
    Write-Error "No available port in range 22001-22999"
    exit 1
}

function Get-ConfigFile([string]$InstanceName) {
    Join-Path (Join-Path $SandboxDir $InstanceName) ".claude-sandbox.json"
}

function Read-InstanceConfig([string]$InstanceName) {
    $config = @{}
    $ConfigFile = Get-ConfigFile $InstanceName
    if (Test-Path $ConfigFile) {
        $parsed = Get-Content $ConfigFile -Raw | ConvertFrom-Json
        if ($parsed) {
            foreach ($prop in $parsed.PSObject.Properties) { $config[$prop.Name] = $prop.Value }
        }
    }
    return $config
}

function Write-InstanceConfig([string]$InstanceName, [hashtable]$Config) {
    # -Depth: the mount entries are nested objects and would otherwise serialize as type names
    $Config | ConvertTo-Json -Depth 5 | Set-Content (Get-ConfigFile $InstanceName)
}

function Get-SshPort([string]$InstanceName) {
    if ($SshPort -ne 0) { return $SshPort }
    $config = Read-InstanceConfig $InstanceName
    if ($config.ContainsKey("port")) {
        return [int]$config["port"]
    }
    return 0
}

function Get-InstanceMounts([string]$InstanceName) {
    $config = Read-InstanceConfig $InstanceName
    $mounts = @()
    if ($config.ContainsKey("mounts") -and $config["mounts"]) {
        $mounts = @($config["mounts"] | ForEach-Object {
            [pscustomobject]@{ source = $_.source; target = $_.target; readOnly = [bool]$_.readOnly }
        })
    }
    # Leading comma: an empty array would otherwise unroll to $null on return
    return ,$mounts
}

function ConvertTo-Mount([string]$Spec) {
    $s = $Spec.Trim()
    $readOnly = $false

    if ($s -match '^(.+):(ro|rw)$') {
        $readOnly = ($Matches[2] -eq 'ro')
        $s = $Matches[1]
    }

    # Match a drive-letter source first, so C:/dev/x:/x splits at the right colon
    if ($s -notmatch '^([A-Za-z]:[\\/].*?):(/.*)$' -and $s -notmatch '^(.+?):(/.*)$') {
        Write-Error "Invalid mount '$Spec'. Expected <host-path>:<container-path>[:ro]"
        exit 1
    }

    $source = $Matches[1]
    $target = $Matches[2].TrimEnd('/')
    # A \\wsl.localhost\<distro>\... source is bound under /mnt/wsl at start (see Mount-WslSources)
    $wsl = ConvertTo-WslSource $source
    # A /-rooted source is a path inside Docker's VM, not a Windows path
    $vmPath = $source.StartsWith('/')

    if (-not $wsl -and -not $vmPath -and -not (Test-Path $source)) {
        Write-Error "Mount source does not exist: $source"
        exit 1
    }

    if ($target -notmatch '^/.') {
        Write-Error "Invalid mount '$Spec'. The container path must be absolute and not '/'"
        exit 1
    }

    if ($target -in $ReservedMountTargets) {
        Write-Error "Cannot mount over $target - it is used by the sandbox itself"
        exit 1
    }

    [pscustomobject]@{
        source   = if ($wsl) { $wsl.Source } elseif ($vmPath) { $source.TrimEnd('/') } else { (Resolve-Path $source).ProviderPath.TrimEnd('\', '/') }
        target   = $target
        readOnly = $readOnly
    }
}

# Parses \\wsl.localhost\<distro>\<path> (or \\wsl$\..., either slash); $null for any other source
function ConvertTo-WslSource([string]$Source) {
    if ($Source -notmatch '^[\\/]{2}wsl(\.localhost|\$)[\\/]([^\\/]+)(.*)$') { return $null }
    $distro = $Matches[2]
    $path = ($Matches[3] -replace '\\', '/').TrimEnd('/')

    if ($distro -notmatch '^[A-Za-z0-9._-]+$') {
        Write-Error "Invalid WSL distro name '$distro' in mount source $Source"
        exit 1
    }
    if (-not $path) {
        Write-Error "Mount a directory inside the distro, not its root: $Source"
        exit 1
    }

    $hash = [System.BitConverter]::ToString(
        [System.Security.Cryptography.SHA256]::Create().ComputeHash(
            [System.Text.Encoding]::UTF8.GetBytes("$($distro.ToLower()):$path")
        )
    ).Replace('-', '').Substring(0, 8).ToLower()
    $slug = (("$($distro.ToLower())-" + ($path -split '/')[-1]) -creplace '[^A-Za-z0-9._-]+', '-').Trim('-')

    [pscustomobject]@{
        Distro   = $distro
        Path     = $path
        Source   = "\\wsl.localhost\$distro" + $path.Replace('/', '\')
        BindPath = "claude-sandbox/$slug-$hash"
    }
}

function ConvertTo-ShellQuoted([string]$Value) {
    "'" + ($Value -replace "'", "'\''") + "'"
}

# Runs in the distro as root. Compares device:inode rather than trusting findmnt, which
# also lists a bind that the /mnt/wsl tmpfs was mounted over and so hides.
$WslBindScript = @'
mountpoint -q /mnt/wsl || { echo "claude-sandbox: /mnt/wsl is not mounted in $D" >&2; exit 1; }
rc=0
bind() {
    [ -d "$1" ] || { echo "claude-sandbox: $1 is not a directory in $D" >&2; return 1; }
    want=$(stat -L -c %d:%i "$1")
    [ "$(stat -c %d:%i "$2" 2>/dev/null)" = "$want" ] && return 0
    new=
    if [ ! -d "$2" ]; then mkdir -p "$2" || return 1; new=1; fi
    if ! mount --bind "$1" "$2"; then
        [ -n "$new" ] && rmdir "$2"
        return 1
    fi
    [ "$(stat -c %d:%i "$2")" = "$want" ] || { echo "claude-sandbox: binding $1 to $2 did not take" >&2; return 1; }
}
'@

# Binds each WSL source onto /mnt/wsl, which every WSL2 distro and Docker's VM share,
# so Docker can mount it as /run/desktop/mnt/host/wsl/... Idempotent; run before every up.
function Mount-WslSources([object[]]$Mounts) {
    $byDistro = [ordered]@{}
    foreach ($mount in $Mounts) {
        $wsl = ConvertTo-WslSource $mount.source
        if (-not $wsl) { continue }
        if (-not $byDistro.Contains($wsl.Distro)) { $byDistro[$wsl.Distro] = @() }
        $byDistro[$wsl.Distro] += $wsl
    }
    if ($byDistro.Count -eq 0) { return }

    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
        Write-Error "WSL mount sources need wsl.exe, which was not found"
        exit 1
    }

    foreach ($distro in $byDistro.Keys) {
        $lines = @("D=$(ConvertTo-ShellQuoted $distro)", $WslBindScript.Replace("`r`n", "`n"))
        foreach ($wsl in $byDistro[$distro]) {
            $lines += "bind $(ConvertTo-ShellQuoted $wsl.Path) $(ConvertTo-ShellQuoted "/mnt/wsl/$($wsl.BindPath)") || rc=1"
        }
        $lines += 'exit $rc'

        # base64 survives both wsl.exe's argument handling and Windows PowerShell's quoting
        $b64 = [Convert]::ToBase64String((New-Object System.Text.UTF8Encoding($false)).GetBytes(($lines -join "`n") + "`n"))
        & wsl.exe -d $distro -u root --exec sh -c "echo $b64 | base64 -d | sh"
        if ($LASTEXITCODE -ne 0) {
            Write-Error "Could not bind the mount sources in WSL distro $distro"
            exit 1
        }
    }
}

function New-WorkspaceMount {
    if (-not (Test-Path $WorkDir)) {
        Write-Error "Workspace directory does not exist: $WorkDir"
        exit 1
    }
    [pscustomobject]@{
        source   = (Resolve-Path $WorkDir).ProviderPath.TrimEnd('\', '/')
        target   = "/workspace"
        readOnly = $false
    }
}

function Update-InstanceMounts([string]$InstanceName) {
    $config = Read-InstanceConfig $InstanceName
    $mounts = Get-InstanceMounts $InstanceName
    $dirty = $false

    # First run for this instance: -WorkDir becomes an ordinary /workspace mount.
    # Seeding does not set MountsChanged - it must not recreate a running container.
    if (-not $config.ContainsKey("mounts")) {
        $mounts = @(New-WorkspaceMount)
        $dirty = $true
    }

    foreach ($spec in $RemoveMount) {
        $target = "/" + $spec.Trim().Trim('/')
        $kept = @($mounts | Where-Object { $_.target -ne $target })
        if ($kept.Count -eq $mounts.Count) {
            Write-Host "No mount at $target"
            continue
        }
        $mounts = $kept
        $script:MountsChanged = $true
        $dirty = $true
        Write-Host "Removed mount: $target"
    }

    foreach ($spec in $Mount) {
        $mount = ConvertTo-Mount $spec
        $existing = @($mounts | Where-Object { $_.target -eq $mount.target })
        if ($existing.Count -eq 1 -and $existing[0].source -eq $mount.source -and $existing[0].readOnly -eq $mount.readOnly) {
            continue
        }
        $mounts = @($mounts | Where-Object { $_.target -ne $mount.target }) + $mount
        $script:MountsChanged = $true
        $dirty = $true
        $mode = if ($mount.readOnly) { " (read-only)" } else { "" }
        Write-Host "Mounting $($mount.source) -> $($mount.target)$mode"
    }

    if ($dirty) {
        $config["mounts"] = @($mounts)
        Write-InstanceConfig $InstanceName $config
    }

    return Write-MountsOverride $mounts
}

function Write-MountsOverride([object[]]$Mounts) {
    $OverrideFile = Join-Path $env:CLAUDE_STATE_DIR "mounts.compose.yml"

    if (-not $Mounts -or $Mounts.Count -eq 0) {
        if (Test-Path $OverrideFile) { Remove-Item $OverrideFile -Force }
        return $null
    }

    $lines = @("services:", "  claude:", "    volumes:")
    foreach ($mount in $Mounts) {
        $wsl = ConvertTo-WslSource $mount.source
        $source = if ($wsl) { "/run/desktop/mnt/host/wsl/$($wsl.BindPath)" } else { $mount.source.Replace('\', '/') }
        if (-not $wsl -and -not $mount.source.StartsWith('/') -and -not (Test-Path $mount.source)) {
            Write-Host "WARNING: mount source no longer exists: $($mount.source)" -ForegroundColor Yellow
        }
        # Long syntax avoids colon-splitting; create_host_path must be explicit or compose
        # falls back to legacy Binds, which silently create a missing source as an empty dir
        $lines += "      - type: bind"
        $lines += "        source: $($source | ConvertTo-Json)"
        $lines += "        target: $($mount.target | ConvertTo-Json)"
        if ($mount.readOnly) { $lines += "        read_only: true" }
        $lines += "        bind:"
        $lines += "          create_host_path: false"
    }

    # Compose (Go YAML) chokes on a BOM, which Windows PowerShell's -Encoding UTF8 would write
    [System.IO.File]::WriteAllText($OverrideFile, ($lines -join "`n") + "`n", (New-Object System.Text.UTF8Encoding($false)))
    return $OverrideFile
}

function Show-Mounts([string]$InstanceName) {
    $mounts = Get-InstanceMounts $InstanceName

    Write-Host ""
    Write-Host "[$InstanceName] mounts:"
    if ($mounts.Count -eq 0) {
        Write-Host "  (none)"
    } else {
        foreach ($mount in $mounts) {
            $mode = if ($mount.readOnly) { " (read-only)" } else { "" }
            Write-Host "  $($mount.source) -> $($mount.target)$mode"
        }
    }
    Write-Host ""
}

function Get-InstanceNetworks([string]$InstanceName) {
    $config = Read-InstanceConfig $InstanceName
    $networks = @()
    if ($config.ContainsKey("networks") -and $config["networks"]) {
        $networks = @($config["networks"] | ForEach-Object { [string]$_ })
    }
    # Leading comma: an empty array would otherwise unroll to $null on return
    return ,$networks
}

function ConvertTo-Network([string]$Spec) {
    $name = $Spec.Trim()
    if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]*$') {
        Write-Error "Invalid network '$Spec'. Expected a Docker network name"
        exit 1
    }
    return $name
}

function Test-DockerNetwork([string]$Name) {
    docker network inspect $Name --format '{{.Name}}' 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

# IPv4 only: the gateway's rules for these subnets are iptables, not ip6tables
function Get-NetworkSubnets([string]$Name) {
    $out = docker network inspect $Name --format '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' 2>$null
    if ($LASTEXITCODE -ne 0) { return ,@() }
    return ,@($out | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch ':' })
}

function Update-InstanceNetworks([string]$InstanceName) {
    $config = Read-InstanceConfig $InstanceName
    $networks = Get-InstanceNetworks $InstanceName
    $dirty = $false

    foreach ($spec in $RemoveNetwork) {
        $name = ConvertTo-Network $spec
        $kept = @($networks | Where-Object { $_ -ne $name })
        if ($kept.Count -eq $networks.Count) {
            Write-Host "Not attached to network $name"
            continue
        }
        $networks = $kept
        $script:NetworksChanged = $true
        $dirty = $true
        Write-Host "Detached from network: $name"
    }

    foreach ($spec in $Network) {
        $name = ConvertTo-Network $spec
        if ($networks -contains $name) { continue }
        $networks = @($networks) + $name
        $script:NetworksChanged = $true
        $dirty = $true
        Write-Host "Attaching the gateway to network: $name"
    }

    if ($dirty) {
        $config["networks"] = @($networks)
        Write-InstanceConfig $InstanceName $config
    }

    return Write-NetworksOverride $networks
}

function Write-NetworksOverride([string[]]$Networks) {
    $OverrideFile = Join-Path $env:CLAUDE_STATE_DIR "networks.compose.yml"

    if (-not $Networks -or $Networks.Count -eq 0) {
        if (Test-Path $OverrideFile) { Remove-Item $OverrideFile -Force }
        $env:SANDBOX_EXTRA_SUBNETS = ""
        return $null
    }

    $subnets = @()
    $declared = @("networks:")
    $attached = @("services:", "  gateway:", "    networks:")
    foreach ($name in $Networks) {
        $found = Get-NetworkSubnets $name
        if ($found.Count -eq 0) {
            Write-Host "WARNING: network not found or has no IPv4 subnet: $name" -ForegroundColor Yellow
        }
        $subnets += $found
        $quoted = $name | ConvertTo-Json
        $declared += "  ${quoted}:"
        $declared += "    external: true"
        $attached += "      ${quoted}:"
    }

    # Read by the gateway's start.sh to open the FORWARD/MASQUERADE rules
    $env:SANDBOX_EXTRA_SUBNETS = ($subnets -join " ")

    # Compose (Go YAML) chokes on a BOM, which Windows PowerShell's -Encoding UTF8 would write
    [System.IO.File]::WriteAllText($OverrideFile, (($declared + $attached) -join "`n") + "`n", (New-Object System.Text.UTF8Encoding($false)))
    return $OverrideFile
}

function Show-Networks([string]$InstanceName) {
    $networks = Get-InstanceNetworks $InstanceName

    Write-Host ""
    Write-Host "[$InstanceName] attached networks:"
    if ($networks.Count -eq 0) {
        Write-Host "  (none)"
    } else {
        foreach ($name in $networks) {
            $subnets = Get-NetworkSubnets $name
            $detail = if ($subnets.Count -eq 0) { "not found" } else { $subnets -join " " }
            Write-Host "  $name ($detail)"
        }
    }
    Write-Host ""
}

function Get-JsonProperty($Object, [string]$Name, $Default) {
    if ($Object -and ($Object.PSObject.Properties.Name -contains $Name) -and $null -ne $Object.$Name) {
        return $Object.$Name
    }
    return $Default
}

# "/workspace" -> "Workspace"; used when launchers are derived from the mount list
function Get-DefaultLauncherLabel([string]$Target) {
    $leaf = @($Target.TrimEnd('/') -split '/')[-1]
    if (-not $leaf) { return "Root" }
    $leaf.Substring(0, 1).ToUpper() + $leaf.Substring(1)
}

function ConvertTo-Launcher([string]$Spec) {
    $s = $Spec.Trim()
    $key = ""

    if ($s -match '^(.*):key=(.)$') {
        $key = $Matches[2]
        $s = $Matches[1]
    }

    if ($s -notmatch '^([^=]+)=(/.*)$') {
        Write-Error "Invalid launcher '$Spec'. Expected <label>=<container-path>[:key=<k>]"
        exit 1
    }

    $label = $Matches[1].Trim()
    $cwd = $Matches[2]
    if ($cwd.Length -gt 1) { $cwd = $cwd.TrimEnd('/') }

    if (-not $label -or $label -match "[`t`r`n]") {
        Write-Error "Invalid launcher '$Spec'. The label must be non-empty and single-line"
        exit 1
    }

    if ($key -eq 'b') {
        Write-Error "Invalid launcher '$Spec'. The key 'b' is reserved for the Bash entry"
        exit 1
    }

    [pscustomobject]@{ label = $label; cwd = $cwd; key = $key }
}

function Get-InstanceLaunchers([string]$InstanceName) {
    $config = Read-InstanceConfig $InstanceName
    $launchers = @()
    if ($config.ContainsKey("launchers") -and $config["launchers"]) {
        $launchers = @(foreach ($l in @($config["launchers"])) {
            [pscustomobject]@{
                label = (Get-JsonProperty $l "label" "Claude")
                cwd   = (Get-JsonProperty $l "cwd" "/workspace")
                key   = [string](Get-JsonProperty $l "key" "")
            }
        })
    }
    return ,$launchers
}

# The list the sandbox actually gets: the explicit one if set, otherwise one
# entry per mount, otherwise a bare /workspace entry.
function Get-ResolvedLaunchers([string]$InstanceName) {
    $launchers = Get-InstanceLaunchers $InstanceName

    if ($launchers.Count -eq 0) {
        # Assigned first: Get-InstanceMounts returns its array wrapped, so piping
        # it straight into ForEach-Object hands over the whole array as one item
        $mounts = Get-InstanceMounts $InstanceName
        $launchers = @(foreach ($m in $mounts) {
            [pscustomobject]@{ label = (Get-DefaultLauncherLabel $m.target); cwd = $m.target; key = "" }
        })
    }

    if ($launchers.Count -eq 0) {
        $launchers = @([pscustomobject]@{ label = "Claude"; cwd = "/workspace"; key = "" })
    }

    $used = @('b') + @($launchers | Where-Object { $_.key } | ForEach-Object { $_.key })
    foreach ($l in $launchers) {
        if ($l.key) { continue }
        $free = @($LauncherKeyPool | Where-Object { $_ -notin $used })
        # Past the pool the entry is still in the menu, just mouse-only
        if ($free.Count -eq 0) { continue }
        $l.key = $free[0]
        $used += $free[0]
    }

    # Not ,-wrapped like Get-InstanceMounts: callers iterate the result directly,
    # and the wrapper would hand them the whole array as a single item. Safe
    # because the fallbacks above guarantee at least one entry.
    return $launchers
}

function Update-InstanceLaunchers([string]$InstanceName) {
    $config = Read-InstanceConfig $InstanceName
    $explicit = $config.ContainsKey("launchers") -and $config["launchers"]
    $launchers = Get-InstanceLaunchers $InstanceName
    $dirty = $false

    # -RemoveLauncher against a derived list has to freeze it first, or the
    # removal would simply be re-derived on the next launch.
    if (-not $explicit -and $RemoveLauncher.Count -gt 0) {
        $derived = Get-ResolvedLaunchers $InstanceName
        $launchers = @(foreach ($l in $derived) {
            [pscustomobject]@{ label = $l.label; cwd = $l.cwd; key = "" }
        })
        $explicit = $true
        $dirty = $true
    }

    foreach ($label in $RemoveLauncher) {
        $kept = @($launchers | Where-Object { $_.label -ne $label.Trim() })
        if ($kept.Count -eq $launchers.Count) {
            Write-Host "No launcher named $label"
            continue
        }
        $launchers = $kept
        $dirty = $true
        Write-Host "Removed launcher: $label"
    }

    # The first -Launcher on an instance replaces the derived list outright
    if ($Launcher.Count -gt 0 -and -not $explicit) {
        $launchers = @()
        $dirty = $true
    }

    foreach ($spec in $Launcher) {
        $l = ConvertTo-Launcher $spec
        $launchers = @($launchers | Where-Object { $_.label -ne $l.label }) + $l
        $dirty = $true
        Write-Host "Launcher: $($l.label) -> $($l.cwd)"
    }

    if ($dirty) {
        $config["launchers"] = @($launchers)
        Write-InstanceConfig $InstanceName $config
    }

    Write-LaunchersFile (Get-ResolvedLaunchers $InstanceName)
}

function Write-LaunchersFile([object[]]$Launchers) {
    $Path = Join-Path $env:CLAUDE_STATE_DIR "launchers.conf"
    if (Test-Path $Path -PathType Container) {
        Remove-Item $Path -Recurse -Force
    }

    # Fields are tab-separated and never empty: the container reads them with
    # `read`, which treats a tab as IFS whitespace, so an empty field would
    # collapse and shift the rest along. An unassigned key is therefore "-".
    $lines = foreach ($l in $Launchers) {
        $key = if ($l.key) { $l.key } else { "-" }
        "$key`t$($l.label)`t$($l.cwd)"
    }
    # Truncated in place (same inode) so the container's bind mount keeps tracking
    # it, and BOM-free because the container splits the first field on a tab.
    [System.IO.File]::WriteAllText($Path, (($lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
}

function Show-Launchers([string]$InstanceName) {
    Write-Host ""
    Write-Host "[$InstanceName] launchers:"
    if ((Get-InstanceLaunchers $InstanceName).Count -eq 0) {
        Write-Host "  (derived from the mount list)"
    }
    foreach ($l in Get-ResolvedLaunchers $InstanceName) {
        $key = if ($l.key) { $l.key } else { "-" }
        Write-Host ("  {0}  {1} -> {2}" -f $key, $l.label, $l.cwd)
    }
    Write-Host "  b  Bash"
    Write-Host ""
}

# Account names become token file names, menu labels and tmux window suffixes
function Test-AccountName([string]$Name) {
    if ($Name -cnotmatch '^[a-z0-9][a-z0-9_-]*$') {
        Write-Error "Invalid account name '$Name'. Use lowercase letters, digits, '-' and '_'"
        return $false
    }
    return $true
}

function Get-AccountsDir([string]$InstanceName) {
    Join-Path (Join-Path $SandboxDir $InstanceName) "accounts"
}

function Get-AccountNames([string]$InstanceName) {
    $dir = Get-AccountsDir $InstanceName
    if (-not (Test-Path $dir -PathType Container)) { return @() }
    @(Get-ChildItem $dir -Filter "*.token" -File | Where-Object { $_.Length -gt 0 } |
        Sort-Object Name | ForEach-Object { $_.BaseName })
}

function Read-AccountToken {
    $secure = Read-Host "Token" -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        return ([Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)).Trim()
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

function Invoke-AddAccount([string]$Name) {
    $InstanceName = Get-InstanceName $Environment

    Write-Host ""
    Write-Host "Paste a token from 'claude setup-token', or press Enter to run it in the sandbox now."
    $token = Read-AccountToken
    if (-not $token) {
        $ctx = Get-ComposeContext
        if (-not (Test-SandboxRunning $ctx.ComposeArgs)) {
            Write-Host "Sandbox not running; starting it to sign in..."
            Invoke-SandboxUp $ctx
        }
        Write-Host ""
        Write-Host "Sign in to the account for '$Name'; the token is printed at the end."
        docker compose @($ctx.ComposeArgs) exec -u claude claude bash -lc 'claude setup-token'
        Write-Host ""
        Write-Host "Paste the token printed above."
        $token = Read-AccountToken
    }
    if (-not $token.StartsWith("sk-ant-")) {
        Write-Error "That is not a Claude token (expected sk-ant-...); nothing was saved"
        exit 1
    }

    $dir = Get-AccountsDir $InstanceName
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $Path = Join-Path $dir "$Name.token"

    # Swapped in by rename rather than rewritten, so the container never reads a
    # half-written token through the directory mount
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, $token, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Path $Path) {
        [System.IO.File]::Replace($tmp, $Path, [NullString]::Value)
    } else {
        [System.IO.File]::Move($tmp, $Path)
    }
    Write-Host "Saved account: $Name"

    # Containers created before accounts existed lack the mount
    $container = "claude-$InstanceName-claude-1"
    if (docker ps -q --filter "name=^$container$" 2>$null) {
        docker exec $container test -x /usr/local/bin/claude-as -a -d /opt/sandbox/accounts 2>$null
        if ($LASTEXITCODE -ne 0) {
            Write-Host "This sandbox predates accounts; -Rebuild it to make them available."
        }
    }
}

function Remove-Accounts([string]$InstanceName) {
    $dir = Get-AccountsDir $InstanceName
    foreach ($name in $RemoveAccount) {
        $Path = Join-Path $dir "$($name.Trim()).token"
        if (Test-Path $Path -PathType Leaf) {
            Remove-Item $Path -Force
            Write-Host "Removed account: $name"
        } else {
            Write-Host "No account named $name"
        }
    }
}

function Show-Accounts([string]$InstanceName) {
    Write-Host ""
    Write-Host "[$InstanceName] accounts:"
    $names = @(Get-AccountNames $InstanceName)
    if ($names.Count -eq 0) {
        Write-Host "  (none - Claude uses the sandbox's own /login)"
    }
    foreach ($n in $names) {
        Write-Host "  $n"
    }
    Write-Host ""
}

function Resolve-Environment {
    $MatchedEnvs = @()

    foreach ($env_ in $ValidEnvironments) {
        $candidate = Join-Path $SandboxDir (Get-InstanceName $env_)
        if (Test-Path $candidate) {
            $MatchedEnvs += $env_
        }
    }

    if ($MatchedEnvs.Count -eq 1) {
        $script:Environment = $MatchedEnvs[0]
        Write-Host "Using environment: $($script:Environment) (inferred from previous use)"
    } elseif ($MatchedEnvs.Count -gt 1) {
        Write-Host ""
        Write-Host "Multiple environments found for this directory: $($MatchedEnvs -join ', ')"
        Write-Host "Please specify one with -Environment <name>"
        Write-Host ""
        exit 1
    }
}

function Invoke-AddFirewallRule {
    if (-not $Environment) {
        Write-Error "-AddFirewallRule requires -Environment"
        return 1
    }

    $name = Get-InstanceName $Environment
    $port = Get-SshPort $name
    if ($port -eq 0) {
        Write-Error "No sandbox found for this environment. Start one first."
        return 1
    }
    $PickerPort = $env:PICKER_SSH_PORT
    if (-not $PickerPort) { $PickerPort = 22000 }

    $rules = @(
        @{ Name = "Claude Sandbox - $name"; Port = $port },
        @{ Name = "Claude Sandbox Picker"; Port = $PickerPort }
    )

    # Filter to only rules that don't already exist
    $needed = @()
    foreach ($rule in $rules) {
        $existing = netsh advfirewall firewall show rule name="$($rule.Name)" 2>$null
        if ($existing -notmatch "Rule Name") {
            $needed += $rule
        }
    }

    if ($needed.Count -eq 0) {
        Write-Host "Firewall rules already exist"
        return 0
    }

    # Build a single command for all rules
    $cmds = $needed | ForEach-Object {
        "netsh advfirewall firewall add rule name='$($_.Name)' dir=in action=allow protocol=TCP localport=$($_.Port)"
    }
    $combined = $cmds -join "; "

    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

    if (-not $isAdmin) {
        $proc = Start-Process powershell -Verb RunAs -Wait -PassThru -ArgumentList "-NoProfile -Command `"$combined`""

        if ($proc.ExitCode -ne 0) {
            Write-Host ""
            Write-Host "ERROR: Failed to add firewall rules." -ForegroundColor Red
            Write-Host ""
            return 1
        }
    } else {
        foreach ($cmd in $cmds) { Invoke-Expression $cmd }
    }

    foreach ($rule in $needed) {
        Write-Host "Added firewall rule: $($rule.Name) (TCP port $($rule.Port))"
    }

    return 0
}

function Invoke-CopySshKeys {
    # Remove authorized_keys if it's a directory.
    # Docker creates a directory when mounting a file that doesn't exist - clean it up if this happened.
    if (Test-Path $AuthorizedKeysFile -PathType Container) {
        Remove-Item $AuthorizedKeysFile -Recurse -Force
    }

    $UserSshDir = Join-Path $env:USERPROFILE ".ssh"
    $keys = @()

    # Fetch all public keys the user can authenticate against
    $pubFiles = Get-ChildItem -Path $UserSshDir -Filter "*.pub" -ErrorAction SilentlyContinue

    foreach ($pub in $pubFiles) {
        $keys += Get-Content $pub.FullName
    }

    # Fetch all keys that can be used to authenticate at the user on this machine
    $UserAuthKeysFile = Join-Path $UserSshDir "authorized_keys"

    if (Test-Path $UserAuthKeysFile) {
        $keys += Get-Content $UserAuthKeysFile
    }

    # Exit if there are no keys to copy
    if ($keys.Count -eq 0) {
        Write-Error "No public keys found in $UserSshDir"
        return 1
    }

    # Preserve the picker's key if it exists in the current file
    if (Test-Path $AuthorizedKeysFile) {
        $pickerKeys = Get-Content $AuthorizedKeysFile | Where-Object { $_ -match 'claude-sandbox-picker$' }
        if ($pickerKeys) { $keys += $pickerKeys }
    }

    # Write the extracted keys to the sandbox authorized_keys file
    $keys = $keys | Sort-Object -Unique
    $keys | Set-Content -Path $AuthorizedKeysFile

    # Inform the user of the result
    Write-Host ""
    Write-Host "Wrote $($keys.Count) key(s) to $AuthorizedKeysFile"
    Write-Host ""

    if (-not $pubFiles) {
        Write-Host "WARNING: No SSH key pair found on this machine." -ForegroundColor Yellow
        Write-Host "  You will not be able to connect from this machine without one." -ForegroundColor Yellow
        Write-Host "  Generate a key pair with: ssh-keygen -t ed25519" -ForegroundColor Yellow
        Write-Host ""
    }

    return 0
}

function Invoke-Connect {
    $InstanceName = Get-InstanceName $Environment
    $Port = Get-SshPort $InstanceName
    if ($Port -eq 0) {
        Write-Error "No sandbox found for this environment. Start one first."
        exit 1
    }
    ssh -o StrictHostKeyChecking=no -p $Port claude@127.0.0.1
}

function Invoke-UpdateClaude {
    $ctx = Get-ComposeContext

    # The install lives in the persistent home volume, so the update sticks.
    # Bring the stack up first if needed (compose builds the image if missing).
    if (-not (Test-SandboxRunning $ctx.ComposeArgs)) {
        Write-Host "Sandbox not running; starting it to apply the update..."
        Invoke-SandboxUp $ctx
    }

    Write-Host ""
    Write-Host "Updating Claude Code in [$($ctx.InstanceName)]..."

    # Unset DISABLE_AUTOUPDATER (set for the running session) so the explicit
    # update is never suppressed.
    docker compose @($ctx.ComposeArgs) exec -T -u claude claude env -u DISABLE_AUTOUPDATER bash -lc 'claude update; echo; claude --version'
}

function Invoke-GatewayDomains([string[]]$GatewayArgs) {
    $ctx = Get-ComposeContext

    if (-not (Test-SandboxRunning $ctx.ComposeArgs)) {
        $conf = Join-Path $env:CLAUDE_STATE_DIR "allowed-domains.conf"
        Write-Error "Sandbox not running. Start it first, or edit $conf and start."
        return 1
    }

    # Out-Host keeps the gateway's output off this function's output stream
    docker compose @($ctx.ComposeArgs) exec -T gateway @GatewayArgs | Out-Host
    return $LASTEXITCODE
}

function Invoke-Picker {
    & (Join-Path (Join-Path $PSScriptRoot "picker") "picker.ps1")
}

function Stop-Picker {
    $PickerCompose = Join-Path (Join-Path $PSScriptRoot "picker") "compose.yml"
    $env:SANDBOX_AUTHORIZED_KEYS = $AuthorizedKeysFile
    docker compose -f $PickerCompose -p claude-picker down 2>$null
}

function Ensure-Picker {
    $PickerDir = Join-Path $PSScriptRoot "picker"
    $PickerComposeArgs = @("-f", (Join-Path $PickerDir "compose.yml"))
    if ($SandboxDev) {
        $PickerComposeArgs += @("-f", (Join-Path $PickerDir "dev.compose.yml"))
    }

    # Ensure authorized keys exist
    if (-not (Test-Path $AuthorizedKeysFile)) {
        New-Item -ItemType File -Force -Path $AuthorizedKeysFile | Out-Null
    }

    $env:SANDBOX_AUTHORIZED_KEYS = $AuthorizedKeysFile
    $env:HOST_HOSTNAME = (hostname)

    $Port = $env:PICKER_SSH_PORT
    if (-not $Port) { $Port = 22000 }

    $running = docker compose @PickerComposeArgs -p claude-picker ps --status running --format "{{.Name}}" 2>$null
    if (-not ($running -match "picker")) {
        docker compose @PickerComposeArgs -p claude-picker up -d --build
        # Both forms: we connect via 127.0.0.1, but older entries used localhost
        ssh-keygen -R "[127.0.0.1]:$Port" 2>$null
        ssh-keygen -R "[localhost]:$Port" 2>$null
    }
}

function Invoke-Start {
    $ctx = Get-ComposeContext

    if (Test-SandboxRunning $ctx.ComposeArgs) {
        if ($NetworksChanged) {
            # Only the gateway changes, but the claude container resolved its gateway
            # IP once at init, so the whole stack goes down rather than risk a stale route
            Write-Host ""
            Write-Host "Restarting the sandbox to apply the network change (tmux sessions are lost)..."
            docker compose @($ctx.ComposeArgs) down
            Invoke-SandboxUp $ctx
            return
        }
        if (-not $MountsChanged) {
            Show-ConnectionInfo $ctx.InstanceName $ctx.Port
            return
        }
        # Mounts are fixed at container creation, so compose has to replace it
        Write-Host ""
        Write-Host "Recreating the sandbox container to apply the mount change (tmux sessions are lost)..."
        Invoke-SandboxUp $ctx
        return
    }

    Invoke-SandboxBuild $ctx
    Invoke-SandboxUp $ctx
}

function Invoke-Restart {
    $ctx = Get-ComposeContext

    if (Test-SandboxRunning $ctx.ComposeArgs) {
        docker compose @($ctx.ComposeArgs) down
    }

    Invoke-SandboxUp $ctx
}

function Invoke-Rebuild {
    $ctx = Get-ComposeContext

    if (Test-SandboxRunning $ctx.ComposeArgs) {
        docker compose @($ctx.ComposeArgs) down
    }

    Stop-Picker

    Invoke-SandboxBuild $ctx
    Invoke-SandboxUp $ctx
}

function Test-SandboxRunning([string[]]$ComposeArgs) {
    $running = docker compose @ComposeArgs ps --status running --format "{{.Name}}" 2>$null
    $running -match $Environment
}

function Get-ComposeContext {
    $InstanceName = Get-InstanceName $Environment
    $ComposeArgs = @("-f", (Join-Path $PSScriptRoot "docker-compose.yml"), "-f", (Join-Path (Join-Path (Join-Path $PSScriptRoot "environments") $Environment) "compose.yml"))

    if ($SandboxDev) {
        $ComposeArgs += @("-f", (Join-Path $PSScriptRoot "dev.compose.yml"))
    }

    $Port = Initialize-ComposeEnvironment $InstanceName

    # Applies -Network/-RemoveNetwork, and exports the subnets the gateway opens up
    $NetworksFile = Update-InstanceNetworks $InstanceName
    if ($NetworksFile) {
        $ComposeArgs += @("-f", $NetworksFile)
    }

    # Applies -Mount/-RemoveMount and regenerates the override from the persisted set
    $MountsFile = Update-InstanceMounts $InstanceName
    if ($MountsFile) {
        $ComposeArgs += @("-f", $MountsFile)
    }

    # Applies -Launcher/-RemoveLauncher and regenerates launchers.conf, which the
    # container re-reads per click — no recreate needed, unlike a mount change
    Update-InstanceLaunchers $InstanceName

    @{ InstanceName = $InstanceName; Port = $Port; ComposeArgs = $ComposeArgs }
}

function Initialize-ComposeEnvironment([string]$InstanceName) {
    # Per-instance state directory
    $env:CLAUDE_STATE_DIR = Join-Path $SandboxDir $InstanceName
    if (-not (Test-Path $env:CLAUDE_STATE_DIR)) {
        New-Item -ItemType Directory -Force -Path $env:CLAUDE_STATE_DIR | Out-Null
    }
    $ClaudeDir = Join-Path $env:CLAUDE_STATE_DIR ".claude"
    if (-not (Test-Path $ClaudeDir)) {
        New-Item -ItemType Directory -Force -Path $ClaudeDir | Out-Null
    }

    # Seed the sandbox's Claude Code settings. Transcripts are pruned after
    # cleanupPeriodDays (default 30); keep roughly ten years instead.
    $SettingsFile = Join-Path $ClaudeDir "settings.json"
    if (-not (Test-Path $SettingsFile)) {
        Set-Content -Path $SettingsFile -Value '{ "cleanupPeriodDays": 3650 }'
    }

    # Per-instance gateway allowlist; must exist so Docker mounts a file, not a directory
    $DomainsFile = Join-Path $env:CLAUDE_STATE_DIR "allowed-domains.conf"
    if (Test-Path $DomainsFile -PathType Container) {
        Remove-Item $DomainsFile -Recurse -Force
    }
    if (-not (Test-Path $DomainsFile)) {
        New-Item -ItemType File -Force -Path $DomainsFile | Out-Null
    }

    # Account tokens for claude-as; must exist so Docker mounts our directory
    $AccountsDir = Get-AccountsDir $InstanceName
    if (Test-Path $AccountsDir -PathType Leaf) {
        Remove-Item $AccountsDir -Force
    }
    if (-not (Test-Path $AccountsDir)) {
        New-Item -ItemType Directory -Force -Path $AccountsDir | Out-Null
    }

    # Resolve or allocate SSH port
    $Port = Get-SshPort $InstanceName
    if ($Port -eq 0) {
        $Port = Find-AvailablePort
    }
    $config = Read-InstanceConfig $InstanceName
    $config["port"] = $Port
    Write-InstanceConfig $InstanceName $config

    $env:COMPOSE_PROJECT_NAME = "claude-$InstanceName"
    $env:SANDBOX_ROOT = $PSScriptRoot
    $env:SANDBOX_ENV = $Environment
    $env:SANDBOX_WORKSPACE = (Split-Path $WorkDir -Leaf)
    $env:HOME = $env:USERPROFILE
    $env:CLAUDE_SSH_PORT = $Port

    # SSH authorized keys file — shared across all instances, user-managed
    # Ensure the file exists so Docker mounts a file, not /dev/null
    $env:SANDBOX_AUTHORIZED_KEYS = $AuthorizedKeysFile

    if (Test-Path $env:SANDBOX_AUTHORIZED_KEYS -PathType Container) {
        Remove-Item $env:SANDBOX_AUTHORIZED_KEYS -Recurse -Force
    }

    if (-not (Test-Path $env:SANDBOX_AUTHORIZED_KEYS)) {
        New-Item -ItemType File -Force -Path $env:SANDBOX_AUTHORIZED_KEYS | Out-Null
    }

    return $Port
}

function Invoke-SandboxBuild([hashtable]$ctx) {
    $BuildArgs = @($ctx.ComposeArgs) + @("build")
    if ($NoCache) { $BuildArgs += "--no-cache" }
    docker compose @BuildArgs
    Initialize-StateDirectory
}

function Invoke-SandboxUp([hashtable]$ctx) {
    Ensure-Picker
    Mount-WslSources (Get-InstanceMounts $ctx.InstanceName)
    docker compose @($ctx.ComposeArgs) up -d
    Wait-ForSshd $ctx.Port
    Show-ConnectionInfo $ctx.InstanceName $ctx.Port
}

function Wait-ForSshd([int]$Port) {
    $ErrorActionPreference = "Continue"

    $retries = 0

    while ($retries -lt 15) {
        $result = ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=1 -p $Port claude@127.0.0.1 echo ok 2>&1

        if ("$result" -eq "ok") {
            break
        }

        Start-Sleep -Milliseconds 500
        $retries++
    }

    $ErrorActionPreference = "Stop"
}

function Initialize-StateDirectory {
    # Ensure .claude.json exists in state dir
    $ClaudeJson = Join-Path $env:CLAUDE_STATE_DIR ".claude.json"

    if (-not (Test-Path $ClaudeJson)) {
        Set-Content -Path $ClaudeJson -Value "{}"
    }

    # Fix ownership so container's claude user (UID 1000) can read/write
    $ClaudeDir = Join-Path $env:CLAUDE_STATE_DIR ".claude"
    docker run --rm -v "${ClaudeDir}:/state" alpine chown -R 1000:1000 /state
    docker run --rm -v "${ClaudeJson}:/state/.claude.json" alpine chown 1000:1000 /state/.claude.json

    # Remove stale SSH host key for this port (both forms — older entries used localhost)
    ssh-keygen -R "[127.0.0.1]:$($env:CLAUDE_SSH_PORT)" 2>$null
    ssh-keygen -R "[localhost]:$($env:CLAUDE_SSH_PORT)" 2>$null
}

function Show-ConnectionInfo([string]$InstanceName, [int]$Port) {
    $HasAuthorizedKeys = (Get-Item $env:SANDBOX_AUTHORIZED_KEYS).Length -gt 0

    $PickerPort = $env:PICKER_SSH_PORT
    if (-not $PickerPort) { $PickerPort = 22000 }

    Write-Host ""
    Write-Host "[$InstanceName] ($Environment)"

    $mounts = Get-InstanceMounts $InstanceName
    if ($mounts.Count -eq 0) {
        Write-Host "  mount: (none)"
    } else {
        foreach ($mount in $mounts) {
            $mode = if ($mount.readOnly) { " (read-only)" } else { "" }
            Write-Host "  mount: $($mount.source) -> $($mount.target)$mode"
        }
    }

    foreach ($l in Get-ResolvedLaunchers $InstanceName) {
        $key = if ($l.key) { "$($l.key)  " } else { "   " }
        Write-Host "  launch: $key$($l.label) -> $($l.cwd)"
    }

    Write-Host ""
    Write-Host "  Connect directly to the sandbox:"
    Write-Host "      ssh -p $Port claude@127.0.0.1"
    Write-Host ""
    Write-Host "  Connect through the sandbox picker:"
    Write-Host "      ssh -p $PickerPort claude@127.0.0.1"
    Write-Host ""

    Show-SshWarnings $HasAuthorizedKeys
}

function Show-SshWarnings([bool]$HasAuthorizedKeys) {
    if (-not $HasAuthorizedKeys) {
        Write-Host "WARNING: No SSH keys configured. You will not be able to connect." -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  Add public keys to: $AuthorizedKeysFile" -ForegroundColor Yellow
        Write-Host "  Or re-run with -CopySshKeys to import from ~/.ssh" -ForegroundColor Yellow
        Write-Host ""
    }

    $UserSshDir = Join-Path $env:USERPROFILE ".ssh"

    if (-not (Test-Path (Join-Path $UserSshDir "*.pub"))) {
        Write-Host "WARNING: No SSH key pair found on this machine." -ForegroundColor Yellow
        Write-Host "  You will not be able to connect from this machine without one." -ForegroundColor Yellow
        Write-Host "  Generate a key pair with: ssh-keygen -t ed25519" -ForegroundColor Yellow
        Write-Host ""
    }
}

# --- Entry point ---

Main
