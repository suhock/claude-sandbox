# Interactive sandbox picker — discovers running/stopped sandboxes, starts and connects.
# Native Windows/PowerShell counterpart to picker.sh.

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# A TUI needs a real console — with stdin/stdout redirected every [Console] call
# below throws "The handle is invalid.", starting with TreatControlCAsInput.
if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) {
    Write-Error "The picker needs an interactive terminal. Over SSH, request a TTY: ssh -t <host> claude-sandbox -Picker"
    exit 1
}

# Force legacy native-arg passing so \"-escaping in docker format strings works
# the same way on PowerShell 5.1 and PowerShell 7.3+ (7.3+ would otherwise use
# Standard/Windows mode and treat the backslashes as literal). Harmless no-op on 5.1.
$PSNativeCommandArgumentPassing = 'Legacy'

# Force UTF-8 output so box-drawing glyphs render (default OEM code page emits ?)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# Target host for sandbox SSH. Mirrors picker.sh — override via PICKER_SSH_HOST.
# Must be an IPv4 literal, not "localhost": that resolves to ::1 first on Windows,
# and Docker Desktop's [::] port bindings black-hole the SYN, so every connect
# stalls for the full 21s TCP timeout before falling back to 127.0.0.1.
$SSH_HOST = if ($env:PICKER_SSH_HOST) { $env:PICKER_SSH_HOST } else { "127.0.0.1" }

# ESC literal — Windows PowerShell 5.1 doesn't understand `e, so build it explicitly.
$ESC      = [char]0x1B
$ESC_CHAR = [char]0x1B

# Color palette (matches picker.sh)
$C_RESET     = "${ESC}[0m"
$C_BOLD      = "${ESC}[1m"
$C_PRIMARY   = "${ESC}[38;5;223m"  # pale yellow
$C_SECONDARY = "${ESC}[38;5;174m"  # claude code pink
$C_TERTIARY  = "${ESC}[38;5;246m"  # neutral gray
$C_STOPPED   = "${ESC}[38;5;240m"  # dark gray
$C_HOVER     = "${ESC}[48;5;237m"  # hovered row background
$C_FG        = "${ESC}[39m"        # default foreground, leaves the background intact

$script:Sandboxes = @()
$script:HostName  = [System.Net.Dns]::GetHostName()

# Screen rows of the clickable entries, filled in by Show-Menu
$script:CurRow        = 1
$script:ItemRows      = @()
$script:QuitRow       = 0
$script:PromptRow     = 0
$script:HoverKind     = ""   # "item" | "quit" | "" (currently painted)
$script:HoverIdx      = -1
$script:HoverWantKind = ""   # where the pointer is; painted once input goes quiet
$script:HoverWantIdx  = -1
$script:PendingSelect = -1
$script:PendingQuit   = $false

function Write-Line([string]$Text) {
    # Write with clear-to-end-of-line, tracking which terminal row comes next.
    # The erase runs before the reset so a row that set a background paints it
    # across the full width; the reset then keeps it from bleeding downward.
    [Console]::Write("$Text${ESC}[K${ESC}[0m`n")
    $script:CurRow++
}

# Alternate screen buffer — keeps the picker's menu out of the client's
# scrollback. Drop to the normal screen around nested SSH calls so connection
# output and errors accumulate there and can be reviewed after the fact.
function Enter-Alt { [Console]::Write("${ESC}[?1049h") }
function Exit-Alt  { [Console]::Write("${ESC}[?1049l") }

# --- Mouse input -------------------------------------------------------------
# Mouse reports only reach a Windows console app if the console re-encodes input
# events as VT sequences (ENABLE_VIRTUAL_TERMINAL_INPUT); without it ReadKey
# never sees them. Quick-edit mode also has to go, or a click starts a text
# selection instead of being delivered. Both are restored on exit.
$script:MouseCapable   = $false
$script:CanWaitInput   = $false
$script:StdInHandle    = [IntPtr]::Zero
$script:SavedInputMode = 0
$script:Native         = $null

function Initialize-Mouse {
    try {
        $members = @'
[DllImport("kernel32.dll", SetLastError = true)]
public static extern IntPtr GetStdHandle(int nStdHandle);
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
[DllImport("kernel32.dll", SetLastError = true)]
public static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);
'@

        # A type can't be redefined once loaded, and a shell that ran an earlier
        # copy of this script already holds one. Naming the type after a hash of
        # its own members means a changed signature list gets a new type instead
        # of quietly reusing the stale one and failing on the missing method.
        $name = 'ConsoleMode' + ('{0:x8}' -f ($members.GetHashCode() -band 0x7fffffff))
        $script:Native = "ClaudeSandbox.$name" -as [type]

        if (-not $script:Native) {
            Add-Type -Namespace ClaudeSandbox -Name $name -MemberDefinition $members -ErrorAction Stop
            $script:Native = "ClaudeSandbox.$name" -as [type]
        }

        $handle = $script:Native::GetStdHandle(-10)  # STD_INPUT_HANDLE

        if ($handle -eq [IntPtr]::Zero -or $handle -eq [IntPtr](-1)) {
            return
        }

        $mode = [uint32]0

        if (-not $script:Native::GetConsoleMode($handle, [ref]$mode)) {
            return
        }

        # +MOUSE_INPUT +EXTENDED_FLAGS +VIRTUAL_TERMINAL_INPUT, -QUICK_EDIT_MODE
        $wanted = [uint32](($mode -bor 0x0010 -bor 0x0080 -bor 0x0200) -band (-bnot 0x0040))

        if (-not $script:Native::SetConsoleMode($handle, $wanted)) {
            return
        }

        $script:StdInHandle    = $handle
        $script:SavedInputMode = $mode
        $script:MouseCapable   = $true
        $script:CanWaitInput   = $true
    } catch {
        # No mouse support (redirected input, older host) — keyboard still works
        $script:MouseCapable = $false
    }
}

# Block until there is something to read, or the refresh falls due. Start-Sleep
# can't help here: every value below the 15.6ms Windows timer granularity sleeps
# the full tick anyway, so polling caps hover updates at ~64Hz while still
# burning a wakeup each tick. The console input handle signals the moment a
# record lands, so this returns immediately under the mouse and costs nothing idle.
function Wait-Input([int]$TimeoutMs) {
    if ($script:CanWaitInput) {
        $rc = $script:Native::WaitForSingleObject($script:StdInHandle, [uint32]$TimeoutMs)

        if ($rc -ne 0xFFFFFFFF) {
            # Signalled with nothing readable means the record was one KeyAvailable
            # discards (key-up, focus). Sleep so that can never become a spin.
            if (-not [Console]::KeyAvailable) {
                Start-Sleep -Milliseconds 15
            }

            return
        }

        $script:CanWaitInput = $false   # handle isn't waitable here — don't retry
    }

    Start-Sleep -Milliseconds ([Math]::Min($TimeoutMs, 250))
}

function Restore-InputMode {
    if ($script:MouseCapable) {
        $script:Native::SetConsoleMode($script:StdInHandle, $script:SavedInputMode) | Out-Null
    }
}

# 1000 for clicks, 1003 to also report bare motion (so rows can highlight under
# the pointer), 1006 for SGR-encoded coordinates. Turned off around nested SSH
# so the remote session owns the mouse.
function Enable-Mouse {
    if ($script:MouseCapable) {
        [Console]::Write("${ESC}[?1000h${ESC}[?1003h${ESC}[?1006h")
    }
}

function Disable-Mouse {
    if ($script:MouseCapable) {
        [Console]::Write("${ESC}[?1006l${ESC}[?1003l${ESC}[?1000l")
    }
}

function Get-Sandboxes {
    $list = New-Object System.Collections.Generic.List[object]

    # Docker format templates — use tab as the field separator. Built by concatenation
    # so the `t escape is interpreted by PowerShell (single-quoted strings wouldn't).
    # Inner quotes are \"-escaped so Windows PowerShell 5.1 doesn't strip them when
    # it builds the native command line (the exe's CRT parses \" back to ").
    $TAB = "`t"
    $runningFmt = '{{.Names}}' + $TAB + '{{.Ports}}' + $TAB + '{{.Label \"sandbox.env\"}}' + $TAB + '{{.Label \"sandbox.workspace\"}}' + $TAB + '{{.Label \"com.docker.compose.project\"}}'
    $stoppedFmt = '{{.Names}}' + $TAB + '{{.Label \"sandbox.env\"}}' + $TAB + '{{.Label \"sandbox.workspace\"}}' + $TAB + '{{.Label \"com.docker.compose.project\"}}'

    # Running sandboxes (gateway containers have the labels + port mapping)
    $runningOut = @(docker ps --filter 'label=sandbox.env' --format $runningFmt 2>$null)

    foreach ($line in $runningOut) {
        if (-not $line) {
            continue
        }

        $parts = $line -split $TAB

        if ($parts.Count -lt 5) {
            continue
        }

        # Extract host port from Ports like "0.0.0.0:22001->22/tcp, ..."
        if ($parts[1] -notmatch ':(\d+)->22/tcp') {
            continue
        }

        $port = [int]$Matches[1]

        $list.Add([pscustomobject]@{
            Name      = $parts[0]
            Project   = $parts[4]
            Port      = $port
            Env       = $parts[2]
            Workspace = $parts[3]
            Running   = $true
        })
    }

    # Stopped sandboxes — skip projects we already have running
    $runningProjects = @($list | ForEach-Object { $_.Project })

    $stoppedOut = @(docker ps -a --filter 'label=sandbox.env' --filter 'status=exited' --format $stoppedFmt 2>$null)

    foreach ($line in $stoppedOut) {
        if (-not $line) {
            continue
        }

        $parts = $line -split $TAB

        if ($parts.Count -lt 4) {
            continue
        }

        $project = $parts[3]
        if ($runningProjects -contains $project) { continue }

        $list.Add([pscustomobject]@{
            Name      = $parts[0]
            Project   = $project
            Port      = 0
            Env       = $parts[1]
            Workspace = $parts[2]
            Running   = $false
        })
    }

    $script:Sandboxes = @($list | Sort-Object Workspace, Env)
}

function Start-Sandbox([string]$Project) {
    # List all containers in the project, start gateway first
    $TAB = "`t"
    $fmt = '{{.Names}}' + $TAB + '{{.Label \"com.docker.compose.service\"}}'
    $containersOut = @(docker ps -a --filter "label=com.docker.compose.project=$Project" --format $fmt 2>$null)

    $gateway = $null
    $others  = @()

    foreach ($line in $containersOut) {
        if (-not $line) {
            continue
        }

        $parts = $line -split $TAB

        if ($parts.Count -lt 2) {
            continue
        }

        if ($parts[1] -eq "gateway") {
            $gateway = $parts[0]
        }
        else {
            $others += $parts[0]
        }
    }

    if ($gateway) {
        docker start $gateway *>$null
    }
    
    foreach ($c in $others) {
        docker start $c *>$null
    }

    # Resolve SSH port from gateway container. `docker port` may emit both an
    # IPv4 and an IPv6 mapping — take the first line, which is sufficient.
    $portOut = @(docker port "$Project-gateway-1" 22 2>$null) | Select-Object -First 1

    if (-not $portOut -or $portOut -notmatch ':(\d+)') {
        return 0
    }

    $port = [int]$Matches[1]

    # Wait for sshd to actually be serving. A plain TCP connect is not enough
    # on Docker Desktop: the host-side port proxy accepts connections the
    # moment Docker publishes the port, so the probe succeeds well before
    # the gateway's socat (and the claude container's sshd) are up. Instead,
    # read the first bytes from the socket and confirm they are an SSH banner
    # ("SSH-..."). Only then is the sandbox actually ready to take logins.
    for ($i = 0; $i -lt 60; $i++) {
        if (Test-SshReady $SSH_HOST $port 1000) {
            return $port
        }

        Start-Sleep -Milliseconds 500
    }

    return 0
}

function Test-SshReady([string]$Target, [int]$Port, [int]$TimeoutMs) {
    $tcp = $null
    try {
        $tcp = [System.Net.Sockets.TcpClient]::new()
        $task = $tcp.ConnectAsync($Target, $Port)

        if (-not ($task.Wait($TimeoutMs) -and $tcp.Connected)) {
            return $false
        }

        $stream = $tcp.GetStream()
        $stream.ReadTimeout = $TimeoutMs
        $buf = [byte[]]::new(4)
        $read = $stream.Read($buf, 0, 4)

        if ($read -lt 4) {
            return $false
        }

        return ([System.Text.Encoding]::ASCII.GetString($buf, 0, 4) -eq 'SSH-')
    } catch {
        # Connection refused, RST after handshake, read timeout — keep retrying
        return $false
    } finally {
        if ($tcp) { $tcp.Dispose() }
    }
}

# Row renderers. They deliberately avoid mid-line resets: a reset would drop the
# hover background before Write-Line's erase-to-end-of-line paints the row.
function Get-ItemLine([int]$Index) {
    $sb  = $script:Sandboxes[$Index]
    $key = (($Index + 1) % 10)
    $env = if ($sb.Env) { $sb.Env } else { "unknown" }
    $ws  = if ($sb.Workspace) { $sb.Workspace } else { "workspace" }

    $bg      = ""
    $mark    = "  "
    $stopped = $C_STOPPED

    if ($script:HoverKind -eq "item" -and $script:HoverIdx -eq $Index) {
        $bg      = $C_HOVER
        $mark    = "${C_PRIMARY}▸ "
        $stopped = $C_TERTIARY
    }

    if ($sb.Running) {
        return "${bg}${mark}${C_PRIMARY}${key}${C_SECONDARY}  ${ws} (${env})${C_TERTIARY} :$($sb.Port)"
    }

    return "${bg}${mark}${C_PRIMARY}${key}${stopped}  ${ws} (${env})"
}

function Get-QuitLine {
    $bg   = ""
    $mark = "  "

    if ($script:HoverKind -eq "quit") {
        $bg   = $C_HOVER
        $mark = "${C_PRIMARY}▸ "
    }

    return "${bg}${mark}${C_PRIMARY}Q${C_FG}  Quit"
}

function Show-Menu {
    # Terminal title + cursor home + hide cursor
    [Console]::Write("${ESC}]0;🟨 $script:HostName`a")
    [Console]::Write("${ESC}[?25l${ESC}[H")

    $script:CurRow   = 1
    $script:ItemRows = @()

    # A full draw paints the pointer's current position, so any pending hover
    # update is satisfied by it rather than repainting a row straight after
    $script:HoverKind = $script:HoverWantKind
    $script:HoverIdx  = $script:HoverWantIdx

    # The hovered sandbox may have disappeared since the last draw
    if ($script:HoverKind -eq "item" -and $script:HoverIdx -ge $script:Sandboxes.Count) {
        $script:HoverKind     = ""
        $script:HoverIdx      = -1
        $script:HoverWantKind = ""
        $script:HoverWantIdx  = -1
    }

    Write-Line ""
    Write-Line "${C_PRIMARY} ▖▖▖ ▟▙ ▗▗▗ ${C_RESET}"
    Write-Line "${C_PRIMARY} ██▙▟▛▜▙▟██ ${C_RESET} ${C_BOLD}Claude Sandbox${C_RESET}"

    $cols = [Console]::WindowWidth
    $header = "${C_TERTIARY}…${C_PRIMARY}████  ████${C_TERTIARY}… $script:HostName "
    $fill = $cols - 14 - $script:HostName.Length

    if ($fill -gt 0) {
        $header += ('…' * $fill)
    }

    Write-Line ($header + $C_RESET)
    Write-Line ""

    if ($script:Sandboxes.Count -eq 0) {
        Write-Line "  ${C_TERTIARY}No sandboxes found${C_RESET}"
    } else {
        Write-Line "  ${C_TERTIARY}Sandbox Instances${C_RESET}"
        Write-Line ""

        for ($i = 0; $i -lt $script:Sandboxes.Count; $i++) {
            $script:ItemRows += $script:CurRow
            Write-Line (Get-ItemLine $i)
        }
    }

    Write-Line ""
    $script:QuitRow = $script:CurRow
    Write-Line (Get-QuitLine)
    Write-Line ""

    # Prompt + clear to end of screen + show cursor
    $script:PromptRow = $script:CurRow
    [Console]::Write("  ${C_TERTIARY}>${C_RESET} ${ESC}[J${ESC}[?25h")
}

# A row repaint, as a string — the caller batches these into one console write
function Get-RowPaint([int]$Row, [string]$Text) {
    return "${ESC}[${Row};1H$Text${ESC}[K${ESC}[0m"
}

# Paint the highlight where the pointer actually is. Called when the input queue
# is empty, so a burst of motion reports costs one repaint instead of one each.
# The whole update goes out in a single [Console]::Write: each console write
# costs ~0.15ms, and five of them per repaint was most of the cost.
function Update-Hover {
    $Kind  = $script:HoverWantKind
    $Index = $script:HoverWantIdx

    if ($Kind -eq $script:HoverKind -and $Index -eq $script:HoverIdx) {
        return
    }

    $oldKind = $script:HoverKind
    $oldIdx  = $script:HoverIdx

    $script:HoverKind = $Kind
    $script:HoverIdx  = $Index

    $paint = "${ESC}[?25l"

    if ($oldKind -eq "item" -and $oldIdx -lt $script:ItemRows.Count) {
        $paint += Get-RowPaint $script:ItemRows[$oldIdx] (Get-ItemLine $oldIdx)
    } elseif ($oldKind -eq "quit") {
        $paint += Get-RowPaint $script:QuitRow (Get-QuitLine)
    }

    if ($Kind -eq "item" -and $Index -lt $script:ItemRows.Count) {
        $paint += Get-RowPaint $script:ItemRows[$Index] (Get-ItemLine $Index)
    } elseif ($Kind -eq "quit") {
        $paint += Get-RowPaint $script:QuitRow (Get-QuitLine)
    }

    [Console]::Write($paint + "${ESC}[$($script:PromptRow);5H${ESC}[?25h")
}

# Which entry (if any) sits on terminal row $Row: the item's index, -2 for the
# quit row, -1 for neither. An int, not a "kind:index" string, so the hot path
# doesn't allocate and split one per report.
function Get-RowHit([int]$Row) {
    for ($i = 0; $i -lt $script:ItemRows.Count; $i++) {
        if ($script:ItemRows[$i] -eq $Row) {
            return $i
        }
    }

    if ($Row -eq $script:QuitRow) {
        return -2
    }

    return -1
}

function Read-KeyOrNull([int]$TimeoutMs) {
    # The rest of a sequence is normally already buffered, so take that path
    # before allocating a deadline — this runs several times per mouse report.
    if ([Console]::KeyAvailable) {
        return [Console]::ReadKey($true).KeyChar
    }

    $deadline = [datetime]::Now.AddMilliseconds($TimeoutMs)

    while (-not [Console]::KeyAvailable) {
        if ([datetime]::Now -ge $deadline) {
            return $null
        }

        Start-Sleep -Milliseconds 1
    }

    return [Console]::ReadKey($true).KeyChar
}

# Parse the remainder of an SGR mouse report (ESC [ < b ; x ; y M|m) and act on it.
# The read loop is inlined rather than calling Read-KeyOrNull per character: a
# PowerShell function call costs more than the work it does here, and this runs
# ~10 times per report at hundreds of reports a second while the mouse moves.
function Read-MouseReport {
    $seq      = ""
    $final    = ""
    $deadline = [datetime]::Now.AddMilliseconds(50)

    while ($true) {
        if (-not [Console]::KeyAvailable) {
            if ([datetime]::Now -ge $deadline) {
                return
            }

            Start-Sleep -Milliseconds 1
            continue
        }

        $c = [Console]::ReadKey($true).KeyChar

        if ($c -ceq 'M' -or $c -ceq 'm') {
            $final = [string]$c
            break
        }

        if (($c -ge '0' -and $c -le '9') -or $c -eq ';') {
            $seq += $c
            continue
        }

        # Truncated report — consume through the next final byte so its leftovers
        # can't land on the menu as keystrokes and connect to a sandbox
        while ($true) {
            $d = Read-KeyOrNull 50

            if ($null -eq $d -or $d -match '^[@-~]$') {
                return
            }
        }
    }

    $parts = $seq -split ';'

    if ($parts.Count -lt 3) {
        return
    }

    $button = [int]$parts[0]
    $row    = [int]$parts[2]

    # Wheel and extra buttons (bits 6-7) never select
    if ($button -band 192) {
        return
    }

    $hit = Get-RowHit $row   # >=0 item index, -2 quit, -1 nothing

    # Motion (bit 5) and releases only move the highlight. The release test must
    # be case-sensitive: -eq would match the 'M' of a press and swallow every click.
    if (($button -band 32) -or $final -ceq 'm') {
        # Only record where the pointer is — the repaint happens once the input
        # queue drains, so a fast drag can't spend its time redrawing rows it has
        # already left behind.
        if ($hit -ge 0) {
            $script:HoverWantKind = "item"
            $script:HoverWantIdx  = $hit
        } elseif ($hit -eq -2) {
            $script:HoverWantKind = "quit"
            $script:HoverWantIdx  = -1
        } else {
            $script:HoverWantKind = ""
            $script:HoverWantIdx  = -1
        }

        return
    }

    # Left button press on an entry
    if (($button -band 3) -eq 0) {
        if ($hit -ge 0) {
            $script:PendingSelect = $hit
        } elseif ($hit -eq -2) {
            $script:PendingQuit = $true
        }
    }
}

# An escape key arrived: mouse report, or a key sequence to swallow
function Read-EscapeSequence {
    # 50ms per key: enough slack for a report that arrives split over a slow link
    $c1 = Read-KeyOrNull 50

    # A lone Esc, or an SS3 key — nothing here drives the menu
    if ($c1 -ne '[') {
        return
    }

    $c2 = Read-KeyOrNull 50

    if ($c2 -eq '<') {
        Read-MouseReport
        return
    }

    # Arrow keys and friends: discard through the sequence's final byte (0x40-0x7e)
    # rather than a fixed count, so the keystroke after it survives.
    if ($c2 -match '^[@-~]$') {
        return
    }

    for ($n = 0; $n -lt 16; $n++) {
        $c = Read-KeyOrNull 50

        if ($null -eq $c -or $c -match '^[@-~]$') {
            return
        }
    }
}

# NOTE: ssh is invoked inline at the call sites (not from a function) so that
# PowerShell doesn't capture its stdout. Capturing breaks ConPTY: ssh detects a
# non-TTY stdout, enters a degraded mode, and the remote tmux UI never paints
# even though keystrokes still flow.

function Get-MenuState {
    # Fingerprint of names + running flags — used to skip redraws when nothing changed
    ($script:Sandboxes | ForEach-Object { "$($_.Name):$($_.Running)" }) -join "`n"
}

# --- Main loop ---

[Console]::TreatControlCAsInput = $false

$prevCursor = [Console]::CursorVisible

Enter-Alt

try {
    $redraw           = $true
    $lastDraw         = [datetime]::MinValue
    $refreshInterval  = [timespan]::FromSeconds(2)
    $menuState        = ""
    $lastCols         = [Console]::WindowWidth
    $mouseReady       = $false

    while ($true) {
        # One probe per pass — everything below keys off whether input is waiting
        $pending = [Console]::KeyAvailable

        if (-not $pending) {
            # Queue drained: settle the highlight on the pointer's last position
            Update-Hover
        }

        # Detect terminal resize
        if ([Console]::WindowWidth -ne $lastCols) {
            $lastCols = [Console]::WindowWidth
            $redraw = $true
        }

        # The periodic refresh waits for a quiet input queue — its two `docker ps`
        # calls block for ~150ms, and mouse reports pile up behind them, which is
        # what makes hover feel laggy. A forced redraw is never deferred, or a user
        # who keeps the mouse moving would never get a menu at all.
        if ($redraw -or ((([datetime]::Now - $lastDraw) -ge $refreshInterval) -and -not $pending)) {
            $prevState = $menuState
            Get-Sandboxes
            $menuState = Get-MenuState

            if ($redraw -or $menuState -ne $prevState) {
                Show-Menu
            }

            $redraw   = $false
            $lastDraw = [datetime]::Now
        }

        # Deferred until after the first paint: compiling the P/Invoke shim costs
        # about half a second, which is too much to spend before the menu appears
        if (-not $mouseReady) {
            Initialize-Mouse
            Enable-Mouse
            $mouseReady = $true
        }

        # Wait for input rather than polling for it, so hover tracks the pointer
        # instead of catching up in 250ms jumps
        if (-not $pending) {
            Wait-Input 200
            continue
        }

        $key = [Console]::ReadKey($true)
        $ch  = $key.KeyChar
        $idx = -1

        if ($ch -eq $ESC_CHAR) {
            # Mouse reports and other escape sequences arrive one key at a time
            Read-EscapeSequence

            if ($script:PendingQuit) {
                break
            }

            $idx = $script:PendingSelect
            $script:PendingSelect = -1
        }
        elseif ($ch -eq 'Q' -or $ch -eq 'q') {
            [Console]::Write("$ch`n")
            break
        }
        elseif ($ch -match '^\d$') {
            $idx = (([int][string]$ch) + 9) % 10
        }

        if ($idx -lt 0 -or $idx -ge $script:Sandboxes.Count) {
            continue
        }

        $sb = $script:Sandboxes[$idx]
        $rc = 0

        Disable-Mouse
        # Drop to the normal screen so connection output lands in scrollback
        Exit-Alt

        if ($sb.Running) {
            [Console]::Write("  ${C_TERTIARY}Connecting...${C_RESET}`n")
            ssh -o StrictHostKeyChecking=no -o ConnectTimeout=3 -p $sb.Port claude@$SSH_HOST
            $rc = $LASTEXITCODE
        } else {
            [Console]::Write("  ${C_TERTIARY}Starting...${C_RESET}`n")
            $port = Start-Sandbox $sb.Project

            if ($port -gt 0) {
                ssh -o StrictHostKeyChecking=no -o ConnectTimeout=3 -p $port claude@$SSH_HOST
                $rc = $LASTEXITCODE
            } else {
                $rc = 1
            }
        }

        if ($rc -ne 0) {
            [Console]::Write("`n  ${C_SECONDARY}Press any key to continue...${C_RESET}")
            [Console]::ReadKey($true) | Out-Null
        }

        Enter-Alt
        Enable-Mouse

        # The pointer has been out of our hands for the whole session
        $script:HoverKind     = ""
        $script:HoverIdx      = -1
        $script:HoverWantKind = ""
        $script:HoverWantIdx  = -1

        while ([Console]::KeyAvailable) {
            [Console]::ReadKey($true) | Out-Null
        }

        $redraw = $true
    }
}
finally {
    Disable-Mouse
    Restore-InputMode
    [Console]::CursorVisible = $prevCursor
    [Console]::Write("${ESC}[?25h")
    Exit-Alt
}
