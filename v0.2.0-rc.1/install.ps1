# Installs pinux on Windows 10 22H2 or Windows 11 inside its own WSL2 distribution.
#
#   irm https://joseaburt.github.io/pinux-releases/install.ps1 | iex
#
# Options are environment variables, because `irm | iex` cannot pass arguments:
#
#   $env:PINUX_YES = '1'        answer yes to every question (needed with no terminal)
#   $env:PINUX_JSON = '1'       one JSON line per step: {"step","status","code"?,"message"?,"url"?}
#   $env:PINUX_NAME = 'pinux'   name of the WSL distribution (change it when "pinux" is taken)
#   $env:PINUX_RELEASE = '...'  where releases are downloaded from (default https://github.com/joseaburt/pinux-releases/releases/download)
#   $env:PINUX_VERSION = 'vX'   the version this script installs (only the one it was packed with)
#
# What it does, in order (docs: proceso-windows.md). Each step leaves its mark in
# %LOCALAPPDATA%\pinux\install.state, so running the command again continues, also after a restart.
#
#   host        Windows build, architecture, virtualization, memory, disk, port 7480, network, a
#               distribution called "pinux" that is not ours.
#   wsl         `wsl --install --no-distribution` elevated (the only UAC prompt) when WSL is missing,
#               `wsl --update` when it is old. A restart leaves a RunOnce entry that runs this again.
#   rootfs      The Debian 13 root file system of the official Docker images, pinned by commit and by
#               SHA-256 below. A file that does not match is deleted and never imported.
#   import      `wsl --import`.
#   isolate     systemd, and /etc/wsl.conf with automount and interop off (C:\ is not visible and no
#               Windows program can be started from inside). The global .wslconfig is never touched.
#   cell        install.sh, checked against the sum written inside this script, through standard
#               input: `wsl.exe -d pinux -- sh -s -- --yes --version <v>`.
#   keepalive   A scheduled task of the user, at sign-in, that keeps one wsl.exe process open.
#   localhost   http://localhost:7480 must answer from Windows. If not: localhost.unreachable, and the
#               console is NOT opened on any other interface (fail closed).
#   sleep       Offers to turn off sleep while plugged in.
#   shims       pinux.cmd and pinux-host.ps1 in %LOCALAPPDATA%\pinux\bin, and that folder in the
#               PATH of the user. They are written by this script, so they carry no Mark of the Web.
#   browser     Opens the one-time set-up link.
#
# Nothing here is a program of ours: only text scripts run on Windows. The script is plain ASCII so
# that Windows PowerShell 5.1 reads it the same way as PowerShell 7, and it uses no syntax newer
# than 5.1 (the analyzer settings in deploy/test/windows check it).
#
# Test hooks (not for people): PINUX_TEST_NO_MAIN=1 defines the functions and does not run them.
#
# Never call `exit` in here: with `irm | iex` it would close the window of the person.

$script:PinuxInstallerVersion = 'v0.2.0-rc.1'
# SHA-256 of the install.sh of this release (tools/release writes it when it packs the release).
$script:PinuxInstallShSha256 = '3d96a58fb18307a0e9e6842abffabfd62eb0d0a735cbca0350dc738a785337e2'

# WSL older than this gets `wsl --update`. 2.0.0 is the first release delivered by the Store with
# systemd support; the real minimum is what the test in docs/prueba-windows.md (W1) finds.
$script:PinuxMinWsl = [version]'2.0.0'
$script:PinuxMinBuild = 19045
$script:PinuxConsolePort = 7480
$script:PinuxMinFreeGb = 30
$script:PinuxDefaultRelease = 'https://github.com/joseaburt/pinux-releases/releases/download'
$script:PinuxGuides = 'https://joseaburt.github.io/pinux-releases/guides'

# Debian 13 (trixie, slim) root file system: the one Debian publishes for its official Docker images
# (github.com/debuerreotype/docker-debian-artifacts, built by debuerreotype). Pinned by the commit of
# each architecture's branch, so the URL never changes, and by SHA-256. Both are chosen here: to
# move to a newer build, change the commit and the sum together (the sum is the SHA-256 of the file).
$script:PinuxRootfs = @{
  amd64 = @{
    Url    = 'https://raw.githubusercontent.com/debuerreotype/docker-debian-artifacts/865e49bb5782df1fa4b4c4d8d474e3583b67bfda/trixie/slim/oci/blobs/rootfs.tar.gz'
    Sha256 = '40748add9f4f6f944f334cbfc286590d6e93f60fb06f6ee7ffa1b894080ad861'
  }
  arm64 = @{
    Url    = 'https://raw.githubusercontent.com/debuerreotype/docker-debian-artifacts/657d5664bd8e7d6833fa48225b8110774cc17666/trixie/slim/oci/blobs/rootfs.tar.gz'
    Sha256 = '48fb00926fe468d83ca04ee6775f36350d17e0f328dfcb03aadb5de0c52ae3f6'
  }
}

# ---------------------------------------------------------------- the world (mocked by the tests)

# Everything that touches Windows, WSL, the registry or the network is one of these small functions.
# The tests replace them with a simulated wsl.exe and a simulated host.

function ConvertTo-PinuxCommandLine {
  param([string[]]$Argument)
  $parts = foreach ($a in $Argument) {
    if ($a -eq '' -or $a -match '[\s"]') { '"' + ($a -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' } else { $a }
  }
  return ($parts -join ' ')
}

# Invoke-PinuxWsl runs wsl.exe and returns @{ ExitCode; Output = <lines> }. The input bytes go to its
# standard input untouched (a text pipe would change the line endings and the encoding). With -Stream
# the lines are shown as they come. wsl.exe writes UTF-16 for some commands: both are decoded.
function Invoke-PinuxWsl {
  param([string[]]$Argument, [byte[]]$InputBytes, [switch]$Stream)
  $info = New-Object System.Diagnostics.ProcessStartInfo
  $info.FileName = 'wsl.exe'
  $info.Arguments = ConvertTo-PinuxCommandLine $Argument
  $info.UseShellExecute = $false
  $info.CreateNoWindow = $true
  $info.RedirectStandardOutput = $true
  $info.RedirectStandardError = $true
  $info.RedirectStandardInput = ($null -ne $InputBytes)
  $info.EnvironmentVariables['WSL_UTF8'] = '1'
  $process = [System.Diagnostics.Process]::Start($info)
  $errorTask = $process.StandardError.ReadToEndAsync()
  if ($null -ne $InputBytes) {
    $process.StandardInput.BaseStream.Write($InputBytes, 0, $InputBytes.Length)
    $process.StandardInput.Close()
  }
  if ($Stream) {
    # The long commands: the lines are shown as they come.
    $reader = New-Object System.IO.StreamReader($process.StandardOutput.BaseStream, (New-Object System.Text.UTF8Encoding($false)))
    $lines = @()
    while ($null -ne ($line = $reader.ReadLine())) {
      Write-PinuxLine $line
      $lines += $line
    }
  } else {
    # wsl.exe writes UTF-16 for some commands (the list of distributions) and UTF-8 for the rest.
    $memory = New-Object System.IO.MemoryStream
    $process.StandardOutput.BaseStream.CopyTo($memory)
    $bytes = $memory.ToArray()
    $text = if ($bytes -contains 0) { [System.Text.Encoding]::Unicode.GetString($bytes) } else { [System.Text.Encoding]::UTF8.GetString($bytes) }
    $lines = @(($text.TrimStart([char]0xFEFF) -replace "`0", '') -split "\r?\n" | Where-Object { $_ -ne '' })
  }
  $process.WaitForExit()
  $stderr = $errorTask.Result -replace "`0", ''
  $lines = @($lines) + @($stderr -split "\r?\n" | Where-Object { $_ -ne '' })
  return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $lines }
}

# Invoke-PinuxWslElevated runs wsl.exe with administrator rights (the one UAC prompt). Its window is
# the elevated process's own, so only the exit code comes back; Declined is $true when the prompt was refused.
function Invoke-PinuxWslElevated {
  param([string[]]$Argument)
  try {
    # The window of the elevated process stays visible: installing WSL takes minutes and it shows progress.
    $process = Start-Process -FilePath 'wsl.exe' -ArgumentList $Argument -Verb RunAs -Wait -PassThru
    $code = $process.ExitCode
    if ($null -eq $code) { $code = 0 }
    return [pscustomobject]@{ ExitCode = [int]$code; Declined = $false }
  } catch {
    return [pscustomobject]@{ ExitCode = -1; Declined = $true }
  }
}

# Get-PinuxHostFact: what the checks of the host need to know.
function Get-PinuxHostFact {
  $os = Get-CimInstance -ClassName Win32_OperatingSystem
  $computer = Get-CimInstance -ClassName Win32_ComputerSystem
  $cpu = @(Get-CimInstance -ClassName Win32_Processor)[0]
  $arch = $env:PROCESSOR_ARCHITEW6432
  if (-not $arch) { $arch = $env:PROCESSOR_ARCHITECTURE }
  $current = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
  $build = [int]$os.BuildNumber
  $display = $current.DisplayVersion
  if (-not $display) { $display = $current.ReleaseId }
  $family = if ($build -ge 22000) { 'Windows 11' } else { 'Windows 10' }
  $drive = New-Object System.IO.DriveInfo([System.IO.Path]::GetPathRoot($env:LOCALAPPDATA))
  # With WSL or Hyper-V already running, the firmware flag reads false: the hypervisor is the proof.
  $virtualization = ([bool]$computer.HypervisorPresent) -or ([bool]$cpu.VirtualizationFirmwareEnabled)
  return [pscustomobject]@{
    Build          = $build
    Name           = ("$family $display").Trim()
    Architecture   = $arch
    MemoryGb       = [math]::Round([double]$os.TotalVisibleMemorySize / 1MB, 1)
    FreeGb         = [math]::Round([double]$drive.AvailableFreeSpace / 1GB, 0)
    Virtualization = $virtualization
  }
}

# Get-PinuxPortOwner: who listens on the port of the console on Windows, or $null.
function Get-PinuxPortOwner {
  param([int]$Port)
  $listener = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $listener) { return $null }
  $process = Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue
  $name = if ($process) { $process.ProcessName } else { 'an unknown program' }
  return [pscustomobject]@{ Name = $name; Id = $listener.OwningProcess }
}

# Test-PinuxEgress: HTTPS to GitHub, where the Debian root file system comes from.
function Test-PinuxEgress {
  try {
    $null = Invoke-WebRequest -Uri 'https://raw.githubusercontent.com/' -UseBasicParsing -Method Head -TimeoutSec 20
    return $true
  } catch {
    # Any answer, even an error status, proves the connection works.
    return ($null -ne $_.Exception.Response)
  }
}

# Save-PinuxFile downloads a file, or copies it when the release is a directory (tests).
function Save-PinuxFile {
  param([string]$Source, [string]$Path)
  if ($Source -match '^https?://') {
    Invoke-WebRequest -Uri $Source -OutFile $Path -UseBasicParsing
  } else {
    Copy-Item -LiteralPath $Source -Destination $Path -Force
  }
}

# Test-PinuxRebootPending: Windows says it must restart (Component Based Servicing or Windows Update).
function Test-PinuxRebootPending {
  $keys = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
  )
  foreach ($key in $keys) { if (Test-Path -LiteralPath $key) { return $true } }
  return $false
}

$script:PinuxRunOnceKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'
$script:PinuxRunOnceName = 'pinux-install'

function Save-PinuxRunOnce {
  param([string]$Command)
  Set-ItemProperty -Path $script:PinuxRunOnceKey -Name $script:PinuxRunOnceName -Value $Command
}

function Clear-PinuxRunOnce {
  Remove-ItemProperty -Path $script:PinuxRunOnceKey -Name $script:PinuxRunOnceName -ErrorAction SilentlyContinue
}

# Register-PinuxKeepAlive: a task of the user, at sign-in, with no window. The method that hides the
# window is conhost.exe --headless (the console host of Windows run without a window); W13 and W14
# in docs/prueba-windows.md test it on a real PC, and the Run key below is the fallback when the
# task cannot be created without administrator rights.
function Register-PinuxKeepAlive {
  param([string]$Name, [string]$Distro)
  $arguments = "--headless wsl.exe -d $Distro --exec sleep infinity"
  try {
    $action = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument $arguments
    $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
      -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $null = Register-ScheduledTask -TaskName $Name -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force
    Start-ScheduledTask -TaskName $Name
    return 'task'
  } catch {
    $run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    Set-ItemProperty -Path $run -Name $Name -Value ('conhost.exe ' + $arguments)
    Start-Process -FilePath 'conhost.exe' -ArgumentList $arguments -WindowStyle Hidden
    return 'run-key'
  }
}

function Open-PinuxUrl {
  param([string]$Url)
  Start-Process $Url
}

# Get-PinuxAcSleepMinute: minutes before the PC sleeps on mains power (0 = never), or $null if unknown.
# powercfg is localised, so the number is read from its hexadecimal fields: AC comes before DC.
function Get-PinuxAcSleepMinute {
  $lines = @(& powercfg.exe /query SCHEME_CURRENT SUB_SLEEP STANDBYIDLE 2>$null)
  $values = @($lines | ForEach-Object { if ($_ -match '0x([0-9a-fA-F]{8})\s*$') { [Convert]::ToInt64($Matches[1], 16) } })
  if ($values.Count -lt 2) { return $null }
  return [int]($values[$values.Count - 2] / 60)
}

function Disable-PinuxAcSleep {
  & powercfg.exe /change standby-timeout-ac 0
}

function Read-PinuxAnswer {
  param([string]$Question)
  return (Read-Host -Prompt "$Question [Y/n]")
}

# Test-PinuxHealth: does the console answer on localhost from Windows? Any HTTP answer counts, even an
# error status: it shows the forwarding of WSL works. (The console has no /healthz yet.)
function Test-PinuxHealth {
  param([int]$Port)
  try {
    $null = Invoke-WebRequest -Uri "http://localhost:$Port/healthz" -UseBasicParsing -TimeoutSec 5
    return $true
  } catch {
    return ($null -ne $_.Exception.Response)
  }
}

function Get-PinuxUserPath {
  return [Environment]::GetEnvironmentVariable('Path', 'User')
}

function Save-PinuxUserPath {
  param([string]$Value)
  [Environment]::SetEnvironmentVariable('Path', $Value, 'User')
}

function Wait-PinuxSecond {
  param([int]$Second)
  Start-Sleep -Seconds $Second
}

# ---------------------------------------------------------------- output

function Get-PinuxSymbol {
  if ($null -eq $script:PinuxUtf8) {
    $script:PinuxUtf8 = $false
    try { $script:PinuxUtf8 = ([Console]::OutputEncoding.CodePage -eq 65001) } catch { $script:PinuxUtf8 = $false }
  }
  if ($script:PinuxUtf8) {
    return @{ Ok = [string][char]0x2713; Warn = '!'; Err = [string][char]0x2717 }
  }
  return @{ Ok = 'ok'; Warn = '!'; Err = 'x' }
}

# The one place that writes to the screen: an installer talks to a person, and colours help.
function Write-PinuxLine {
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'An interactive installer writes to the screen.')]
  param([string]$Text, [string]$Kind = 'plain')
  if ($script:PinuxJson -and $Kind -ne 'raw') { return }
  switch ($Kind) {
    'ok' { Write-Host $Text -ForegroundColor Green }
    'warn' { Write-Host $Text -ForegroundColor Yellow }
    'error' { Write-Host $Text -ForegroundColor Red }
    default { Write-Host $Text }
  }
}

function ConvertTo-PinuxJsonText {
  param([string]$Text)
  return (($Text -replace '\\', '\\') -replace '"', '\"' -replace "[\r\n\t]+", ' ')
}

# Write-PinuxEvent: a JSON line with PINUX_JSON=1.
function Write-PinuxEvent {
  param([string]$Step, [string]$Status, [string]$Code, [string]$Message, [string]$Url)
  if (-not $script:PinuxJson) { return }
  $line = '{"step":"' + $Step + '","status":"' + $Status + '"'
  if ($Code) { $line += ',"code":"' + $Code + '"' }
  if ($Message) { $line += ',"message":"' + (ConvertTo-PinuxJsonText $Message) + '"' }
  if ($Url) { $line += ',"url":"' + (ConvertTo-PinuxJsonText $Url) + '"' }
  Write-PinuxLine ($line + '}') 'raw'
}

function Write-PinuxGood {
  param([string]$Step, [string]$Message, [string]$Status = 'ok')
  Write-PinuxEvent -Step $Step -Status $Status -Message $Message
  Write-PinuxLine ("$((Get-PinuxSymbol).Ok) $Message") 'ok'
}

function Write-PinuxWarn {
  param([string]$Step, [string]$Code, [string]$Message, [string]$Fix)
  Write-PinuxEvent -Step $Step -Status 'warning' -Code $Code -Message ($Message + $(if ($Fix) { " $Fix" } else { '' }))
  Write-PinuxLine ("$((Get-PinuxSymbol).Warn) $Message [code=$Code]") 'warn'
  if ($Fix) { Write-PinuxLine "  $Fix" }
  Write-PinuxLine "  Guide: $script:PinuxGuides/windows.es.html#$Code"
}

# Exit-PinuxInstall stops the installer, naming the code. Level 'warning' stops with exit code 0
# (a restart is not a failure).
function Exit-PinuxInstall {
  param([string]$Step, [string]$Code, [string]$Message, [string]$Fix, [string]$Level = 'error')
  if ($Level -eq 'warning') {
    Write-PinuxWarn -Step $Step -Code $Code -Message $Message -Fix $Fix
    $script:PinuxExitCode = 0
  } else {
    Write-PinuxEvent -Step $Step -Status 'error' -Code $Code -Message ($Message + $(if ($Fix) { " $Fix" } else { '' }))
    Write-PinuxLine ("$((Get-PinuxSymbol).Err) $Message [code=$Code]") 'error'
    if ($Fix) { Write-PinuxLine "  $Fix" 'error' }
    Write-PinuxLine "  Guide: $script:PinuxGuides/windows.es.html#$Code" 'error'
    $script:PinuxExitCode = 1
  }
  throw 'pinux-exit'
}

# ---------------------------------------------------------------- options and state

function Get-PinuxOption {
  $safe = '^[A-Za-z0-9._~:/\\@+=-]+$'
  $option = @{
    Yes     = ($env:PINUX_YES -eq '1')
    Json    = ($env:PINUX_JSON -eq '1')
    Name    = 'pinux'
    Release = $script:PinuxDefaultRelease
    Version = $script:PinuxInstallerVersion
  }
  if ($env:PINUX_NAME) { $option.Name = $env:PINUX_NAME }
  if ($env:PINUX_RELEASE) { $option.Release = $env:PINUX_RELEASE }
  if ($env:PINUX_VERSION) { $option.Version = $env:PINUX_VERSION }
  $option.Release = $option.Release.TrimEnd('/', '\')
  if ($option.Name -notmatch '^[A-Za-z][A-Za-z0-9._-]{0,31}$') {
    Exit-PinuxInstall -Step 'options' -Code 'install.step-failed' "PINUX_NAME '$($option.Name)' is not a valid distribution name." 'Use letters, digits, dot, dash and underscore, starting with a letter.'
  }
  foreach ($key in 'Release', 'Version') {
    if ($option[$key] -notmatch $safe) {
      Exit-PinuxInstall -Step 'options' -Code 'install.step-failed' "PINUX_$($key.ToUpper()) has characters that are not allowed." 'Use a plain address or version, with no spaces or quotes.'
    }
  }
  return $option
}

function Get-PinuxPath {
  $base = [System.IO.Path]::Combine($env:LOCALAPPDATA, 'pinux')
  return @{
    Base  = $base
    State = [System.IO.Path]::Combine($base, 'install.state')
    Wsl   = [System.IO.Path]::Combine($base, 'wsl')
    Cache = [System.IO.Path]::Combine($base, 'cache')
    Bin   = [System.IO.Path]::Combine($base, 'bin')
  }
}

function Read-PinuxState {
  if (-not (Test-Path -LiteralPath $script:PinuxPath.State)) { return @() }
  return @(Get-Content -LiteralPath $script:PinuxPath.State | Where-Object { $_ -match '\S' })
}

# Test-PinuxMark: the step finished for this version (or, with -AnyVersion, for any).
function Test-PinuxMark {
  param([string]$Step, [switch]$AnyVersion)
  foreach ($line in (Read-PinuxState)) {
    if ($AnyVersion) { if ($line -like "$Step *") { return $true } }
    elseif ($line -eq "$Step $($script:PinuxVersion)") { return $true }
  }
  return $false
}

function Save-PinuxMark {
  param([string]$Step)
  $kept = @(Read-PinuxState | Where-Object { $_ -notlike "$Step *" })
  $text = (($kept + "$Step $($script:PinuxVersion)") -join "`n") + "`n"
  $null = New-Item -ItemType Directory -Force -Path $script:PinuxPath.Base
  $temp = $script:PinuxPath.State + '.tmp'
  [System.IO.File]::WriteAllText($temp, $text, (New-Object System.Text.UTF8Encoding($false)))
  Move-Item -LiteralPath $temp -Destination $script:PinuxPath.State -Force
}

function Clear-PinuxMark {
  param([string[]]$Step)
  $kept = @(Read-PinuxState | Where-Object { $line = $_; -not ($Step | Where-Object { $line -like "$_ *" }) })
  [System.IO.File]::WriteAllText($script:PinuxPath.State, (($kept -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
}

# ---------------------------------------------------------------- WSL helpers

# Get-PinuxWslVersion: the version of WSL, or $null when WSL is not installed (or not usable yet).
function Get-PinuxWslVersion {
  try { $result = Invoke-PinuxWsl -Argument @('--version') } catch { return $null }
  if ($result.ExitCode -ne 0) { return $null }
  foreach ($line in $result.Output) {
    if ($line -match '(\d+\.\d+\.\d+(?:\.\d+)?)') { return [version]$Matches[1] }
  }
  return $null
}

function Get-PinuxDistro {
  try { $result = Invoke-PinuxWsl -Argument @('--list', '--quiet') } catch { return @() }
  return @($result.Output | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[A-Za-z0-9._-]+$' })
}

# Invoke-PinuxInDistro runs a command inside the distribution as root.
function Invoke-PinuxInDistro {
  param([string[]]$Command, [byte[]]$InputBytes, [switch]$Stream)
  $argument = @('-d', $script:PinuxOption.Name, '-u', 'root', '--exec') + $Command
  if ($null -ne $InputBytes) { return Invoke-PinuxWsl -Argument $argument -InputBytes $InputBytes -Stream:$Stream }
  return Invoke-PinuxWsl -Argument $argument -Stream:$Stream
}

# New-PinuxWslConf: the isolation of the distribution (docs: proceso-windows.md, step 4).
function Get-PinuxWslConf {
  $lines = @(
    '[boot]', 'systemd=true',
    '[automount]', 'enabled=false', 'mountFsTab=false',
    '[interop]', 'enabled=false', 'appendWindowsPath=false'
  )
  return (($lines -join "`n") + "`n")
}

function ConvertTo-PinuxByteArray {
  param([string]$Text)
  return (New-Object System.Text.UTF8Encoding($false)).GetBytes($Text)
}

# The command the RunOnce entry runs after a restart: the same command, with the same options.
function Get-PinuxRerunCommand {
  $option = $script:PinuxOption
  $set = "`$env:PINUX_NAME='$($option.Name)'; `$env:PINUX_RELEASE='$($option.Release)'; `$env:PINUX_VERSION='$($option.Version)'; "
  if ($option.Yes) { $set += "`$env:PINUX_YES='1'; " }
  $source = "$($option.Release)/$($option.Version)/install.ps1"
  $fetch = if ($source -match '^https?://') { "irm '$source'" } else { "Get-Content -Raw -LiteralPath '$source'" }
  return "powershell.exe -NoProfile -NoExit -ExecutionPolicy Bypass -Command `"$set$fetch | iex`""
}

# ---------------------------------------------------------------- 1. host

function Invoke-PinuxStepHost {
  $fact = Get-PinuxHostFact
  if ($fact.Build -lt $script:PinuxMinBuild) {
    Exit-PinuxInstall -Step 'host' -Code 'windows.old' "$($fact.Name) (build $($fact.Build)) is older than Windows 10 22H2." 'Update Windows, or use a Linux machine or a server.'
  }
  $arch = switch ($fact.Architecture) { 'AMD64' { 'amd64' } 'ARM64' { 'arm64' } default { $null } }
  if (-not $arch) {
    Exit-PinuxInstall -Step 'host' -Code 'arch.unsupported' "There is no pinux release for $($fact.Architecture)." 'pinux runs on amd64 and arm64.'
  }
  $script:PinuxArch = $arch
  if (-not $fact.Virtualization) {
    Exit-PinuxInstall -Step 'host' -Code 'virtualization.disabled' 'Virtualization is off in the firmware (BIOS/UEFI).' 'Turn it on (Intel VT-x, AMD-V or SVM), restart and run the command again.'
  }
  if ($fact.MemoryGb -lt 3.5) {
    Exit-PinuxInstall -Step 'host' -Code 'memory.low' "This PC has $($fact.MemoryGb) GB of memory; pinux needs 8 GB." 'Use a PC with more memory.'
  }
  if ($fact.FreeGb -lt $script:PinuxMinFreeGb) {
    Exit-PinuxInstall -Step 'host' -Code 'disk.low' "Only $($fact.FreeGb) GB are free on the drive of %LOCALAPPDATA%; pinux needs $($script:PinuxMinFreeGb) GB." 'Free some space and run the command again.'
  }
  $owner = Get-PinuxPortOwner -Port $script:PinuxConsolePort
  $ours = (Test-PinuxMark 'import-started' -AnyVersion) -and ($owner -and $owner.Name -match '^wsl')
  if ($owner -and -not $ours) {
    Exit-PinuxInstall -Step 'host' -Code 'port.taken' "Port $($script:PinuxConsolePort) on 127.0.0.1 is used by $($owner.Name) (pid $($owner.Id))." 'Stop that program and run the command again.'
  }
  if (-not (Test-PinuxEgress)) {
    Exit-PinuxInstall -Step 'host' -Code 'network.no-egress' 'Cannot reach GitHub over HTTPS.' 'Check the connection, the firewall or the proxy.'
  }
  Test-PinuxDistroConflict
  $shown = if ($arch -eq 'amd64') { 'x64' } else { $arch }
  Write-PinuxGood -Step 'host' -Message ("$($fact.Name) ($shown), $([math]::Round($fact.MemoryGb)) GB memory, $($fact.FreeGb) GB free, virtualization on")
  if ($fact.MemoryGb -lt 7) {
    Write-PinuxWarn -Step 'host' -Code 'memory.low' "This PC has $($fact.MemoryGb) GB of memory; 8 GB is recommended." 'It can work, slowly.'
  }
}

# Test-PinuxDistroConflict: a distribution with our name that is not ours is never touched.
function Test-PinuxDistroConflict {
  $name = $script:PinuxOption.Name
  if ((Get-PinuxDistro) -contains $name) {
    if (-not (Test-PinuxMark 'import-started' -AnyVersion)) {
      Exit-PinuxInstall -Step 'host' -Code 'distro.conflict' "A WSL distribution called '$name' already exists and it is not ours; it was left untouched." "Rename it (wsl --export, wsl --unregister, wsl --import), or choose another name: `$env:PINUX_NAME = 'pinux2'."
    }
  }
}

# ---------------------------------------------------------------- 2. WSL

function Request-PinuxReboot {
  Save-PinuxRunOnce (Get-PinuxRerunCommand)
  Exit-PinuxInstall -Step 'wsl' -Code 'wsl.reboot-pending' 'Windows needs to restart. After you log in again, this window will reopen and continue by itself.' 'Restart now, then sign in.' -Level warning
}

function Invoke-PinuxStepWsl {
  $version = Get-PinuxWslVersion
  if ($null -eq $version) {
    Write-PinuxWarn -Step 'wsl' -Code 'wsl.missing' 'WSL is not installed. Windows will ask for permission to install it.' '(UAC prompt)'
    $result = Invoke-PinuxWslElevated -Argument @('--install', '--no-distribution')
    if ($result.Declined) {
      Exit-PinuxInstall -Step 'wsl' -Code 'wsl.missing' 'WSL was not installed: administrator rights were not given.' 'Run the command again and accept the prompt, or install WSL yourself (wsl --install --no-distribution).'
    }
    if ($result.ExitCode -eq 3010 -or (Test-PinuxRebootPending)) { Request-PinuxReboot }
    if ($result.ExitCode -ne 0) {
      Exit-PinuxInstall -Step 'wsl' -Code 'install.step-failed' "Installing WSL failed (exit code $($result.ExitCode))." 'Fix the cause and run the command again: it continues.'
    }
    $version = Get-PinuxWslVersion
    if ($null -eq $version) { Request-PinuxReboot }
  }
  if ($version -lt $script:PinuxMinWsl) {
    Write-PinuxWarn -Step 'wsl' -Code 'wsl.old' "WSL $version is older than $($script:PinuxMinWsl); updating it." '(wsl --update)'
    $update = Invoke-PinuxWsl -Argument @('--update')
    if ($update.ExitCode -ne 0) {
      Exit-PinuxInstall -Step 'wsl' -Code 'install.step-failed' 'wsl --update failed.' ($update.Output -join ' ')
    }
    $version = Get-PinuxWslVersion
    if ($null -eq $version -or $version -lt $script:PinuxMinWsl) {
      Exit-PinuxInstall -Step 'wsl' -Code 'wsl.old' "WSL is still older than $($script:PinuxMinWsl) after wsl --update." 'Update Windows, or install WSL from the Microsoft Store.'
    }
  }
  Write-PinuxGood -Step 'wsl' -Message "WSL $version"
}

# ---------------------------------------------------------------- 3. Debian

function Get-PinuxFileHash {
  param([string]$Path)
  return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Invoke-PinuxStepDebian {
  # Nothing to download when the machine exists already (a machine removed by hand needs it again).
  if ((Test-PinuxMark import) -and ((Get-PinuxDistro) -contains $script:PinuxOption.Name)) { return }
  $rootfs = $script:PinuxRootfs[$script:PinuxArch]
  $null = New-Item -ItemType Directory -Force -Path $script:PinuxPath.Cache
  $file = [System.IO.Path]::Combine($script:PinuxPath.Cache, "rootfs-$($script:PinuxArch).tar.gz")
  if ((Test-Path -LiteralPath $file) -and (Get-PinuxFileHash $file) -eq $rootfs.Sha256) {
    Write-PinuxGood -Step 'rootfs' -Message 'Debian 13 already downloaded, checksum ok' -Status 'skipped'
  } else {
    $part = "$file.part"
    Write-PinuxLine 'Downloading Debian 13 (about 30 MB)...'
    try { Save-PinuxFile -Source $rootfs.Url -Path $part } catch {
      Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
      Exit-PinuxInstall -Step 'rootfs' -Code 'network.no-egress' "Cannot download Debian 13: $($_.Exception.Message)" 'Check the connection, the firewall or the proxy.'
    }
    if ((Get-PinuxFileHash $part) -ne $rootfs.Sha256) {
      Remove-Item -LiteralPath $part -Force
      Exit-PinuxInstall -Step 'rootfs' -Code 'install.checksum-mismatch' 'The Debian download does not match its checksum; nothing was imported.' 'The download is damaged or was changed on the way. Run the command again; if it repeats, tell us.'
    }
    Move-Item -LiteralPath $part -Destination $file -Force
    Write-PinuxGood -Step 'rootfs' -Message 'Debian 13 downloaded, checksum ok'
  }
  $script:PinuxRootfsFile = $file
}

function Invoke-PinuxStepImport {
  $name = $script:PinuxOption.Name
  $known = (Get-PinuxDistro) -contains $name
  if (Test-PinuxMark import) {
    if ($known) { Write-PinuxGood -Step 'import' -Message "The $name machine already exists" -Status 'skipped'; return }
    # Someone removed the machine: start the steps that depend on it again.
    Clear-PinuxMark @('import', 'isolate', 'cell')
  }
  if ($known) {
    # Test-PinuxDistroConflict already stopped when it is not ours: this one is the cut run's.
    Write-PinuxLine "The $name machine was left by a cut run; continuing with it."
  } else {
    Save-PinuxMark 'import-started'
    $null = New-Item -ItemType Directory -Force -Path $script:PinuxPath.Wsl
    $result = Invoke-PinuxWsl -Argument @('--import', $name, $script:PinuxPath.Wsl, $script:PinuxRootfsFile, '--version', '2')
    if ($result.ExitCode -ne 0) {
      $said = ($result.Output -join ' ')
      if ($said -match '0x80370102') {
        Exit-PinuxInstall -Step 'import' -Code 'virtualization.disabled' 'WSL2 cannot start: virtualization is off in the firmware (BIOS/UEFI).' 'Turn it on (Intel VT-x, AMD-V or SVM), restart and run the command again.'
      }
      Exit-PinuxInstall -Step 'import' -Code 'install.step-failed' 'wsl --import failed.' "$said Fix the cause and run the command again: it continues."
    }
  }
  Save-PinuxMark import
  if ($script:PinuxRootfsFile) { Remove-Item -LiteralPath $script:PinuxRootfsFile -Force -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- 4. isolation and systemd

function Invoke-PinuxStepIsolate {
  if (Test-PinuxMark isolate) { return }
  $name = $script:PinuxOption.Name
  # Before the first real boot: systemd and the few tools install.sh needs (the root file system is minimal).
  $apt = 'DEBIAN_FRONTEND=noninteractive; export DEBIAN_FRONTEND; apt-get update -qq && apt-get install -y -qq --no-install-recommends systemd systemd-sysv dbus ca-certificates curl iproute2'
  Write-PinuxLine 'Preparing the machine (systemd and curl, a minute or two)...'
  $result = Invoke-PinuxInDistro -Command @('sh', '-c', $apt) -Stream
  if ($result.ExitCode -ne 0) {
    Exit-PinuxInstall -Step 'isolate' -Code 'install.step-failed' 'Installing systemd inside the machine failed.' 'Fix the cause (usually the network) and run the command again: it continues.'
  }
  $result = Invoke-PinuxInDistro -Command @('sh', '-c', 'cat > /etc/wsl.conf') -InputBytes (ConvertTo-PinuxByteArray (Get-PinuxWslConf))
  if ($result.ExitCode -ne 0) {
    Exit-PinuxInstall -Step 'isolate' -Code 'install.step-failed' 'Writing /etc/wsl.conf failed.' 'Run the command again: it continues.'
  }
  # Applied by stopping the machine; the next command starts it again with systemd.
  $null = Invoke-PinuxWsl -Argument @('--terminate', $name)
  $ready = $false
  for ($i = 0; $i -lt 30 -and -not $ready; $i++) {
    $state = Invoke-PinuxInDistro -Command @('systemctl', 'is-system-running')
    if ($state.Output -contains 'running' -or $state.Output -contains 'degraded') { $ready = $true } else { Wait-PinuxSecond 2 }
  }
  if (-not $ready) {
    Exit-PinuxInstall -Step 'isolate' -Code 'systemd.missing' 'systemd did not start inside the machine.' 'Update WSL (wsl --update), then run the command again.'
  }
  # Fail closed: never go on with a machine that still sees Windows.
  $check = Invoke-PinuxInDistro -Command @('sh', '-c', 'test ! -e /mnt/c/Windows && test ! -e /proc/sys/fs/binfmt_misc/WSLInterop && test ! -e /proc/sys/fs/binfmt_misc/WSLInterop-late')
  if ($check.ExitCode -ne 0) {
    Exit-PinuxInstall -Step 'isolate' -Code 'install.step-failed' 'The machine can still see your Windows files or start Windows programs; the cell was not installed in it.' "Remove it with: wsl --unregister $name"
  }
  Save-PinuxMark isolate
  Write-PinuxGood -Step 'isolate' -Message 'pinux machine ready (isolated from your files)'
}

# ---------------------------------------------------------------- 5. the cell, through standard input

# Get-PinuxInstallSh: install.sh of this release, checked against the sum written in this script,
# with Unix line endings.
function Get-PinuxInstallSh {
  $option = $script:PinuxOption
  if ($script:PinuxInstallShSha256 -like '*@*') {
    Exit-PinuxInstall -Step 'cell' -Code 'install.checksum-mismatch' 'This script is a template: it has no checksum of install.sh.' 'Use the install.ps1 published with a release.'
  }
  $null = New-Item -ItemType Directory -Force -Path $script:PinuxPath.Cache
  $file = [System.IO.Path]::Combine($script:PinuxPath.Cache, 'install.sh')
  try { Save-PinuxFile -Source "$($option.Release)/$($option.Version)/install.sh" -Path $file } catch {
    Exit-PinuxInstall -Step 'cell' -Code 'network.no-egress' "Cannot download install.sh from $($option.Release)/$($option.Version)." 'Check the connection, the firewall or the proxy.'
  }
  if ((Get-PinuxFileHash $file) -ne $script:PinuxInstallShSha256) {
    Remove-Item -LiteralPath $file -Force
    Exit-PinuxInstall -Step 'cell' -Code 'install.checksum-mismatch' 'install.sh does not match its checksum; nothing was run.' 'The download is damaged or was changed on the way. Run the command again; if it repeats, tell us.'
  }
  $bytes = [System.IO.File]::ReadAllBytes($file)
  Remove-Item -LiteralPath $file -Force
  return , ([byte[]]@($bytes | Where-Object { $_ -ne 13 }))
}

function Invoke-PinuxStepCell {
  if (Test-PinuxMark cell) { Write-PinuxGood -Step 'cell' -Message 'pinux is already installed inside' -Status 'skipped'; return }
  $option = $script:PinuxOption
  $installSh = Get-PinuxInstallSh
  $argument = @('sh', '-s', '--', '--yes', '--version', $option.Version)
  if ($option.Release -match '^https?://' -and $option.Release -ne $script:PinuxDefaultRelease) { $argument += @('--release', $option.Release) }
  $result = Invoke-PinuxInDistro -Command $argument -InputBytes $installSh -Stream
  if ($result.ExitCode -ne 0) {
    Exit-PinuxInstall -Step 'cell' -Code 'install.step-failed' "The installer inside the machine stopped (exit code $($result.ExitCode))." 'The messages above say why; fix it and run the command again: it continues.'
  }
  foreach ($line in $result.Output) {
    if ($line -match '(http://localhost:\d+/setup#\S+)') { $script:PinuxLink = $Matches[1] }
  }
  Save-PinuxMark cell
  Write-PinuxGood -Step 'cell' -Message 'pinux installed inside, service started'
}

# ---------------------------------------------------------------- 6. keep it alive

function Invoke-PinuxStepKeepAlive {
  if (Test-PinuxMark keepalive) { Write-PinuxGood -Step 'keepalive' -Message 'It starts when you log in' -Status 'skipped'; return }
  $how = Register-PinuxKeepAlive -Name 'pinux' -Distro $script:PinuxOption.Name
  if ($how -eq 'run-key') {
    Write-PinuxWarn -Step 'keepalive' -Code 'install.step-failed' 'The scheduled task could not be created; it starts from the Run key of your user instead.' 'It works the same: it starts when you log in.'
  }
  Save-PinuxMark keepalive
  Write-PinuxGood -Step 'keepalive' -Message 'It will start when you log in'
}

# ---------------------------------------------------------------- 7. localhost

function Invoke-PinuxStepLocalhost {
  $port = $script:PinuxConsolePort
  $up = $false
  for ($i = 0; $i -lt 30 -and -not $up; $i++) {
    if (Test-PinuxHealth -Port $port) { $up = $true } else { Wait-PinuxSecond 2 }
  }
  if ($up) { Write-PinuxGood -Step 'localhost' -Message "http://localhost:$port answers from Windows"; return }
  $inside = Invoke-PinuxInDistro -Command @('curl', '-sS', '-o', '/dev/null', '--max-time', '5', "http://127.0.0.1:$port/")
  if ($inside.ExitCode -eq 0) {
    Exit-PinuxInstall -Step 'localhost' -Code 'localhost.unreachable' "The console answers inside the machine but not on http://localhost:$port in Windows." 'Steps: (1) wsl --shutdown, then run `pinux machine start`; (2) look in %USERPROFILE%\.wslconfig for networkingMode=mirrored or localhostForwarding=false (pinux does not change that file); (3) check that a VPN or firewall is not blocking localhost. The console was not opened anywhere else.'
  }
  Exit-PinuxInstall -Step 'localhost' -Code 'console.unreachable' "The console does not answer inside the machine either (port $port)." 'Look at the log: wsl -d pinux -u root --exec journalctl -u pinux'
}

# ---------------------------------------------------------------- 8. sleep

function Invoke-PinuxStepSleep {
  if (Test-PinuxMark sleep) { return }
  $minutes = Get-PinuxAcSleepMinute
  if ($null -eq $minutes -or $minutes -eq 0) { return }
  Write-PinuxWarn -Step 'sleep' -Code 'sleep.enabled' "Your PC sleeps after $minutes min on mains power; the cell stops while it sleeps." ''
  $yes = $script:PinuxOption.Yes
  if (-not $yes) {
    try { $answer = Read-PinuxAnswer "Your PC sleeps after $minutes min: turn that off?" } catch { $answer = 'n' }
    $yes = ($answer -notmatch '^(n|no)$')
  }
  Save-PinuxMark sleep
  if ($yes) {
    Disable-PinuxAcSleep
    Write-PinuxGood -Step 'sleep' -Message 'Sleep on mains power is off (powercfg /change standby-timeout-ac 0)'
  } else {
    Write-PinuxLine 'Sleep left as it is.'
  }
}

# ---------------------------------------------------------------- 9. the pinux command

# Get-PinuxCmdShim: pinux.cmd. Some commands are resolved on Windows; the rest go into the machine.
function Get-PinuxCmdShim {
  $name = $script:PinuxOption.Name
  $lines = @(
    '@echo off',
    'rem Written by install.ps1. Commands about the machine and the uninstall run on Windows; the rest, inside it.',
    'if /i "%~1"=="machine" goto host',
    'if /i "%~1"=="uninstall" goto host',
    'if /i "%~1"=="doctor" goto host',
    "wsl.exe -d $name -u root --exec pinux %* & exit /b",
    ':host',
    'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0pinux-host.ps1" %* & exit /b'
  )
  return (($lines -join "`r`n") + "`r`n")
}

function Add-PinuxToUserPath {
  param([string]$Folder)
  $current = Get-PinuxUserPath
  $entries = @($current -split ';' | Where-Object { $_ -ne '' })
  if (-not ($entries | Where-Object { $_.TrimEnd('\') -ieq $Folder.TrimEnd('\') })) {
    Save-PinuxUserPath (($entries + $Folder) -join ';')
  }
  # This window too, so `pinux` works right away.
  if (-not (($env:Path -split ';') | Where-Object { $_.TrimEnd('\') -ieq $Folder.TrimEnd('\') })) { $env:Path = "$env:Path;$Folder" }
}

function Invoke-PinuxStepShim {
  $bin = $script:PinuxPath.Bin
  $null = New-Item -ItemType Directory -Force -Path $bin
  $ascii = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllText([System.IO.Path]::Combine($bin, 'pinux.cmd'), (Get-PinuxCmdShim), $ascii)
  [System.IO.File]::WriteAllText([System.IO.Path]::Combine($bin, 'pinux-host.ps1'), (Get-PinuxHostScript), $ascii)
  Add-PinuxToUserPath $bin
  Save-PinuxMark shim
  Write-PinuxGood -Step 'shim' -Message 'The pinux command is ready (open a new window to use it everywhere)'
}

# ---------------------------------------------------------------- pinux-host.ps1

# The script that answers `pinux machine`, `pinux doctor` and `pinux uninstall` on Windows. It shares
# the functions above that talk to WSL, so there is one copy of them.
function Get-PinuxHostScript {
  $shared = foreach ($f in 'ConvertTo-PinuxCommandLine', 'Invoke-PinuxWsl', 'Write-PinuxLine', 'Get-PinuxDistro', 'Test-PinuxHealth', 'Get-PinuxUserPath', 'Save-PinuxUserPath', 'Get-PinuxAcSleepMinute') {
    "function $f {`n" + (Get-Command $f -CommandType Function).Definition + "`n}`n"
  }
  $header = @"
# Written by install.ps1 (pinux $($script:PinuxInstallerVersion)). Do not edit: the installer writes it again.
`$script:PinuxDistro = '$($script:PinuxOption.Name)'
`$script:PinuxConsolePort = $($script:PinuxConsolePort)
`$script:PinuxJson = `$false

"@
  return ($header + ($shared -join "`n") + "`n" + $script:PinuxHostBody)
}

$script:PinuxHostBody = @'
function Invoke-PinuxMachineStart {
  $null = Start-ScheduledTask -TaskName 'pinux' -ErrorAction SilentlyContinue
  if (-not (Get-ScheduledTask -TaskName 'pinux' -ErrorAction SilentlyContinue)) {
    Start-Process -FilePath 'conhost.exe' -ArgumentList "--headless wsl.exe -d $script:PinuxDistro --exec sleep infinity" -WindowStyle Hidden
  }
  for ($i = 0; $i -lt 30; $i++) {
    if (Test-PinuxHealth -Port $script:PinuxConsolePort) { Write-PinuxLine "pinux machine started: http://localhost:$($script:PinuxConsolePort)" 'ok'; return 0 }
    Start-Sleep -Seconds 2
  }
  Write-PinuxLine 'The machine started but the console does not answer yet: pinux doctor' 'warn'
  return 1
}

function Invoke-PinuxMachineStop {
  # The task first: it restarts the keep-alive process when it dies.
  Stop-ScheduledTask -TaskName 'pinux' -ErrorAction SilentlyContinue
  $null = Invoke-PinuxWsl -Argument @('-d', $script:PinuxDistro, '-u', 'root', '--exec', 'systemctl', 'stop', 'pinux')
  $null = Invoke-PinuxWsl -Argument @('--terminate', $script:PinuxDistro)
  Write-PinuxLine 'pinux machine stopped. `pinux machine start` starts it again.' 'ok'
  return 0
}

function Get-PinuxMachineStatus {
  $list = Invoke-PinuxWsl -Argument @('--list', '--verbose')
  $row = $list.Output | Where-Object { $_ -match "(^|\s)$([regex]::Escape($script:PinuxDistro))\s" } | Select-Object -First 1
  $state = if ($row -match 'Running') { 'running' } elseif ($row) { 'stopped' } else { 'missing' }
  $console = if (Test-PinuxHealth -Port $script:PinuxConsolePort) { 'answers' } else { 'does not answer' }
  Write-PinuxLine "machine $($script:PinuxDistro): $state; console http://localhost:$($script:PinuxConsolePort) $console"
  if ($state -eq 'running' -and $console -eq 'answers') { return 0 }
  return 1
}

# The checks that only Windows can make; the cell's own run inside the machine.
function Invoke-PinuxHostDoctor {
  $status = 0
  if ((Get-PinuxDistro) -notcontains $script:PinuxDistro) {
    Write-PinuxLine "x The $($script:PinuxDistro) machine does not exist. [code=distro.conflict]" 'error'
    return 1
  }
  if (-not (Get-ScheduledTask -TaskName 'pinux' -ErrorAction SilentlyContinue)) {
    Write-PinuxLine '! No scheduled task keeps the machine alive: it may stop when no window is open. [code=machine.stopped]' 'warn'
  }
  $sleep = Get-PinuxAcSleepMinute
  if ($null -ne $sleep -and $sleep -gt 0) {
    Write-PinuxLine '! Your PC sleeps on mains power; the cell stops while it sleeps. [code=sleep.enabled]' 'warn'
  }
  Write-PinuxLine 'i The cell runs only while you are signed in to Windows. [code=session.required]'
  if (-not (Test-PinuxHealth -Port $script:PinuxConsolePort)) {
    Write-PinuxLine "x The console does not answer on http://localhost:$($script:PinuxConsolePort). [code=localhost.unreachable]" 'error'
    $status = 1
  }
  $inside = Invoke-PinuxWsl -Argument @('-d', $script:PinuxDistro, '-u', 'root', '--exec', 'pinux', 'doctor')
  $inside.Output | ForEach-Object { Write-PinuxLine $_ }
  if ($inside.ExitCode -ne 0) { $status = 1 }
  return $status
}

# pinux uninstall: the export comes out of the machine first; nothing is deleted without it.
function Invoke-PinuxHostUninstall {
  param([bool]$Yes)
  $name = $script:PinuxDistro
  if (-not $Yes) {
    Write-PinuxLine "This removes the $name machine and everything inside it, the scheduled task and $env:LOCALAPPDATA\pinux. Your data is copied to your user folder first. WSL itself stays installed."
    $answer = Read-Host -Prompt 'Continue? [y/N]'
    if ($answer -notmatch '^(y|yes)$') { Write-PinuxLine 'Nothing was changed.'; return 1 }
  }
  $present = (Get-PinuxDistro) -contains $name
  if ($present) {
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $target = [System.IO.Path]::Combine($env:USERPROFILE, "pinux-export-$stamp.tar.gz")
    $inside = '/root/pinux-export.tar.gz'
    $made = Invoke-PinuxWsl -Argument @('-d', $name, '-u', 'root', '--exec', 'pinuxd', 'export', '--out', $inside)
    if ($made.ExitCode -ne 0) {
      Write-PinuxLine ('x pinux export failed, so nothing was deleted: ' + ($made.Output -join ' ')) 'error'
      Write-PinuxLine '  Start the machine (pinux machine start) and try again.' 'error'
      return 1
    }
    Copy-PinuxFromDistro -Distro $name -Path $inside -Destination $target
    if (-not (Test-Path -LiteralPath $target) -or (Get-Item -LiteralPath $target).Length -eq 0) {
      Write-PinuxLine 'x The export could not be copied to Windows, so nothing was deleted.' 'error'
      return 1
    }
    Write-PinuxLine "ok Your data is in $target" 'ok'
    Stop-ScheduledTask -TaskName 'pinux' -ErrorAction SilentlyContinue
    $null = Invoke-PinuxWsl -Argument @('--unregister', $name)
  }
  Unregister-ScheduledTask -TaskName 'pinux' -Confirm:$false -ErrorAction SilentlyContinue
  Remove-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'pinux' -ErrorAction SilentlyContinue
  Remove-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce' -Name 'pinux-install' -ErrorAction SilentlyContinue
  $bin = [System.IO.Path]::Combine($env:LOCALAPPDATA, 'pinux', 'bin')
  $kept = @((Get-PinuxUserPath) -split ';' | Where-Object { $_ -ne '' -and $_.TrimEnd('\') -ine $bin })
  Save-PinuxUserPath ($kept -join ';')
  Remove-Item -LiteralPath ([System.IO.Path]::Combine($env:LOCALAPPDATA, 'pinux')) -Recurse -Force -ErrorAction SilentlyContinue
  Write-PinuxLine 'ok pinux is removed. WSL stays installed: to remove it too, use Windows features or `wsl --uninstall`.' 'ok'
  return 0
}

# Copy-PinuxFromDistro copies a file out of the machine byte by byte (a text pipe would damage it).
function Copy-PinuxFromDistro {
  param([string]$Distro, [string]$Path, [string]$Destination)
  $info = New-Object System.Diagnostics.ProcessStartInfo
  $info.FileName = 'wsl.exe'
  $info.Arguments = "-d $Distro -u root --exec cat $Path"
  $info.UseShellExecute = $false
  $info.CreateNoWindow = $true
  $info.RedirectStandardOutput = $true
  $process = [System.Diagnostics.Process]::Start($info)
  $out = [System.IO.File]::Create($Destination)
  try { $process.StandardOutput.BaseStream.CopyTo($out) } finally { $out.Close() }
  $process.WaitForExit()
}

function Invoke-PinuxHost {
  param([string[]]$Argument)
  $command = if ($Argument.Count -gt 0) { $Argument[0] } else { '' }
  $rest = @($Argument | Select-Object -Skip 1)
  switch ($command) {
    'machine' {
      switch ($(if ($rest.Count -gt 0) { $rest[0] } else { '' })) {
        'start' { return (Invoke-PinuxMachineStart) }
        'stop' { return (Invoke-PinuxMachineStop) }
        'status' { return (Get-PinuxMachineStatus) }
        default { Write-PinuxLine 'Usage: pinux machine start|stop|status' 'error'; return 2 }
      }
    }
    'doctor' { return (Invoke-PinuxHostDoctor) }
    'uninstall' { return (Invoke-PinuxHostUninstall -Yes ($rest -contains '--yes')) }
    default { Write-PinuxLine "pinux-host: unknown command '$command'" 'error'; return 2 }
  }
}

if (-not $env:PINUX_TEST_NO_MAIN) {
  $result = @(Invoke-PinuxHost -Argument $args)
  exit ([int]$result[-1])
}
'@

# ---------------------------------------------------------------- main

function Install-Pinux {
  $ErrorActionPreference = 'Stop'
  $ProgressPreference = 'SilentlyContinue'
  $script:PinuxExitCode = 0
  $script:PinuxLink = ''
  $script:PinuxArch = ''
  $script:PinuxRootfsFile = ''
  $script:PinuxJson = ($env:PINUX_JSON -eq '1')
  try {
    # Windows PowerShell 5.1 may not speak TLS 1.2 by default.
    if ($PSVersionTable.PSVersion.Major -lt 6) {
      [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }
    $script:PinuxOption = Get-PinuxOption
    $script:PinuxVersion = $script:PinuxInstallerVersion
    if ($script:PinuxInstallerVersion -like '*@*') {
      Exit-PinuxInstall -Step 'options' -Code 'install.checksum-mismatch' 'This script is a template: it has no version or checksum.' 'Use the install.ps1 published with a release.'
    }
    if ($script:PinuxOption.Version -ne 'latest' -and $script:PinuxOption.Version -ne $script:PinuxInstallerVersion) {
      Exit-PinuxInstall -Step 'options' -Code 'install.version-unknown' "This installer carries the checksums of $($script:PinuxInstallerVersion) only, not of $($script:PinuxOption.Version)." "Use the install.ps1 published with $($script:PinuxOption.Version): $($script:PinuxOption.Release)/$($script:PinuxOption.Version)/install.ps1"
    }
    $script:PinuxOption.Version = $script:PinuxInstallerVersion
    $script:PinuxPath = Get-PinuxPath
    $script:PinuxJson = $script:PinuxOption.Json
    Write-PinuxLine "pinux installer $($script:PinuxInstallerVersion)"
    Clear-PinuxRunOnce
    Invoke-PinuxStepHost
    Invoke-PinuxStepWsl
    Invoke-PinuxStepDebian
    Invoke-PinuxStepImport
    Invoke-PinuxStepIsolate
    Invoke-PinuxStepCell
    Invoke-PinuxStepKeepAlive
    Invoke-PinuxStepLocalhost
    Invoke-PinuxStepSleep
    Invoke-PinuxStepShim
    Save-PinuxMark done
    Write-PinuxEvent -Step done -Status ok -Message 'installed'
    Write-PinuxLine 'The cell runs only while you are signed in to Windows; for an anchor that never stops, use a Linux machine or a server. [code=session.required]'
    Open-PinuxLink
  } catch {
    if ($_.Exception.Message -ne 'pinux-exit') {
      $script:PinuxExitCode = 1
      Write-PinuxEvent -Step unexpected -Status error -Code install.step-failed -Message $_.Exception.Message
      Write-PinuxLine ("$((Get-PinuxSymbol).Err) Something failed: $($_.Exception.Message) [code=install.step-failed]") 'error'
      Write-PinuxLine '  Run the command again: it continues where it stopped.' 'error'
    }
  }
  Set-Variable -Name LASTEXITCODE -Value $script:PinuxExitCode -Scope Global
}

function Open-PinuxLink {
  if (-not $script:PinuxLink) {
    $result = Invoke-PinuxInDistro -Command @('pinuxd', 'setup-link', '--dir', '/var/lib/pinux')
    foreach ($line in $result.Output) {
      if ($line -match '(http://localhost:\d+/setup#\S+)') { $script:PinuxLink = $Matches[1] }
    }
  }
  if (-not $script:PinuxLink) {
    $url = "http://localhost:$($script:PinuxConsolePort)"
    Write-PinuxEvent -Step link -Status ok -Message 'No new set-up link was issued (the set-up may be finished already).' -Url $url
    Write-PinuxLine "No new set-up link was issued (the set-up may be finished already). Open $url"
    return
  }
  Write-PinuxEvent -Step link -Status ok -Message 'Open this link to finish (it works once)' -Url $script:PinuxLink
  Write-PinuxLine 'Opening your browser to finish...'
  Write-PinuxLine "If it does not open, this link works once: $($script:PinuxLink)"
  try { Open-PinuxUrl -Url $script:PinuxLink } catch { Write-PinuxLine 'Could not open the browser; open the link above.' 'warn' }
}

if (-not $env:PINUX_TEST_NO_MAIN) { Install-Pinux }
