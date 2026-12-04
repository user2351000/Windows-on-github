param(
  [ValidateSet('start', 'setup-parsec', 'open-browser', 'wait', 'cleanup')]
  [string]$Mode = 'start'
)

$ErrorActionPreference = 'Stop'

$temp = $env:RUNNER_TEMP
$voxl = Join-Path $temp 'voxl.exe'
$voxlVersion = '0.4.1'
$voxlSha256 = 'af8ce592d4a0eeca1dee8f55be9ed2165c3e942aac277cdde16e09ba783c7fee'

function Wait-ForLocalPort([int]$Port, [string]$ServiceName) {
  for ($attempt = 0; $attempt -lt 60; $attempt++) {
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
      $client.Connect('127.0.0.1', $Port)
      return
    } catch {
      Start-Sleep -Seconds 1
    } finally {
      $client.Dispose()
    }
  }
  throw "$ServiceName did not start listening on port $Port."
}

function Get-BrowserProfileDirectory {
  if ($env:DESKTOP_PROFILE_DIR) {
    return [System.IO.Path]::GetFullPath($env:DESKTOP_PROFILE_DIR)
  }
  return Join-Path $env:USERPROFILE 'ChromeProfile'
}

function Close-DesktopBrowser([string]$ProfileDirectory) {
  if (-not $ProfileDirectory) {
    return
  }

  $chromeProcesses = {
    Get-CimInstance Win32_Process -Filter "Name = 'chrome.exe'" |
      Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($ProfileDirectory, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 }
  }

  foreach ($chrome in (& $chromeProcesses)) {
    $process = Get-Process -Id $chrome.ProcessId -ErrorAction SilentlyContinue
    if ($process -and $process.MainWindowHandle -ne 0) {
      $process.CloseMainWindow() | Out-Null
    }
  }

  $shutdownDeadline = [DateTime]::UtcNow.AddSeconds(30)
  do {
    $remainingChromeProcesses = @(& $chromeProcesses)
    if ($remainingChromeProcesses.Count -eq 0) {
      break
    }
    Start-Sleep -Milliseconds 500
  } while ([DateTime]::UtcNow -lt $shutdownDeadline)

  foreach ($chrome in $remainingChromeProcesses) {
    Stop-Process -Id $chrome.ProcessId -Force -ErrorAction SilentlyContinue
  }
  $shutdownDeadline = [DateTime]::UtcNow.AddSeconds(10)
  do {
    $remainingChromeProcesses = @(& $chromeProcesses)
    if ($remainingChromeProcesses.Count -eq 0) {
      break
    }
    Start-Sleep -Milliseconds 250
  } while ([DateTime]::UtcNow -lt $shutdownDeadline)
  if ($remainingChromeProcesses.Count -gt 0) {
    throw 'Chrome processes using the saved profile did not exit; refusing to archive an active profile.'
  }
}

if ($Mode -eq 'setup-parsec') {
  if (-not $env:DESKTOP_PASSWORD) {
    throw 'A viewer password is required when starting the Parsec host.'
  }
  winget install --id Parsec.Parsec --exact --silent --scope machine --accept-source-agreements --accept-package-agreements
  if ($LASTEXITCODE -ne 0) {
    throw "Parsec installation failed with exit code $LASTEXITCODE."
  }
  $parsec = Join-Path $env:ProgramFiles 'Parsec\parsecd.exe'
  if (-not (Test-Path $parsec)) {
    throw "Parsec host executable was not found at $parsec."
  }
  Start-Process -FilePath $parsec
  return
}

if ($Mode -eq 'open-browser') {
  if ($env:DESKTOP_BROWSER) {
    if ($env:DESKTOP_BROWSER -ne 'chrome') {
      throw "Unsupported browser '$env:DESKTOP_BROWSER'. Only Chrome is supported."
    }
    $browserPath = 'C:\Program Files\Google\Chrome\Application\chrome.exe'
    if (-not (Test-Path $browserPath)) {
      throw "Chrome is not installed at $browserPath."
    }
    $profileDirectory = Get-BrowserProfileDirectory
    New-Item -ItemType Directory -Force -Path $profileDirectory | Out-Null
    Start-Process -FilePath $browserPath -ArgumentList @("--user-data-dir=`"$profileDirectory`"", 'https://duckduckgo.com/') | Out-Null
  }
  return
}

if ($Mode -eq 'wait' -or $Mode -eq 'cleanup') {
  $processStateFile = Join-Path $temp 'windows-desktop-processes.json'
  if (-not (Test-Path -LiteralPath $processStateFile)) {
    if ($Mode -eq 'wait') {
      throw 'Desktop process state was not found.'
    }
    return
  }

  $processState = Get-Content -LiteralPath $processStateFile -Raw | ConvertFrom-Json
  $tunnelStatusFile = $processState.TunnelStatusFile
  $knownHostsFile = $processState.KnownHostsFile
  try {
    if ($Mode -eq 'wait' -and $processState.TunnelProcessId) {
      $tunnelProcess = Get-Process -Id $processState.TunnelProcessId -ErrorAction SilentlyContinue
      if ($tunnelProcess) {
        $tunnelProcess.WaitForExit()
      }
      if (-not $tunnelStatusFile -or -not (Test-Path -LiteralPath $tunnelStatusFile)) {
        $stdoutLog = Get-Content -LiteralPath (Join-Path $temp 'windows-desktop-tunnel.stdout.log') -Raw -ErrorAction SilentlyContinue
        $stderrLog = Get-Content -LiteralPath (Join-Path $temp 'windows-desktop-tunnel.stderr.log') -Raw -ErrorAction SilentlyContinue
        $tunnelDiagnosticFile = Join-Path $temp 'windows-desktop-tunnel-diagnostic.log'
        $tunnelDiagnostic = Get-Content -LiteralPath $tunnelDiagnosticFile -Raw -ErrorAction SilentlyContinue
        throw "Desktop tunnel exited without reporting a status. Node stdout: $stdoutLog Node stderr: $stderrLog SSH output: $tunnelDiagnostic"
      }
      $tunnelExitCode = [int](Get-Content -LiteralPath $tunnelStatusFile -Raw)
      if ($tunnelExitCode -ne 0) {
        $tunnelDiagnosticFile = Join-Path $temp 'windows-desktop-tunnel-diagnostic.log'
        $tunnelDiagnostic = Get-Content -LiteralPath $tunnelDiagnosticFile -Raw -ErrorAction SilentlyContinue
        throw "Desktop tunnel exited with code $tunnelExitCode. SSH output: $tunnelDiagnostic"
      }
    }
  } finally {
    foreach ($processId in @($processState.TunnelProcessId, $processState.VoxlProcessId)) {
      if ($processId) {
        Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
      }
    }
    Close-DesktopBrowser $processState.BrowserProfileDirectory
    Remove-Item -LiteralPath $processStateFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $temp 'windows-desktop-ready') -Force -ErrorAction SilentlyContinue
    if ($knownHostsFile) {
      Remove-Item -LiteralPath $knownHostsFile -Force -ErrorAction SilentlyContinue
    }
  }
  return
}

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class DesktopDisplay
{
  private const int EnumCurrentSettings = -1;
  private const int ChangeTest = 2;
  private const int DisplayWidth = 0x80000;
  private const int DisplayHeight = 0x100000;

  public struct ResolutionResult
  {
    public int Result;
    public int Width;
    public int Height;
  }

  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
  private struct DevMode
  {
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
    public string DeviceName;
    public short SpecVersion;
    public short DriverVersion;
    public short Size;
    public short DriverExtra;
    public int Fields;
    public short Orientation;
    public short PaperSize;
    public short PaperLength;
    public short PaperWidth;
    public short Scale;
    public short Copies;
    public short DefaultSource;
    public short PrintQuality;
    public short Color;
    public short Duplex;
    public short YResolution;
    public short TTOption;
    public short Collate;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
    public string FormName;
    public short LogPixels;
    public int BitsPerPel;
    public int PelsWidth;
    public int PelsHeight;
    public int DisplayFlags;
    public int DisplayFrequency;
    public int ICMMethod;
    public int ICMIntent;
    public int MediaType;
    public int DitherType;
    public int Reserved1;
    public int Reserved2;
    public int PanningWidth;
    public int PanningHeight;
  }

  [DllImport("user32.dll", CharSet = CharSet.Auto)]
  private static extern bool EnumDisplaySettings(string deviceName, int modeNumber, ref DevMode devMode);

  [DllImport("user32.dll", CharSet = CharSet.Auto)]
  private static extern int ChangeDisplaySettings(ref DevMode devMode, int flags);

  private static int TrySetMode(ref DevMode mode)
  {
    var testResult = ChangeDisplaySettings(ref mode, ChangeTest);
    if (testResult != 0)
      return testResult;

    return ChangeDisplaySettings(ref mode, 0);
  }

  private static double ModeDistance(DevMode mode, int width, int height)
  {
    var widthRatio = (double)mode.PelsWidth / width;
    var heightRatio = (double)mode.PelsHeight / height;
    var aspectRatio = ((double)mode.PelsWidth / mode.PelsHeight) / ((double)width / height);
    return Math.Abs(Math.Log(widthRatio)) + Math.Abs(Math.Log(heightRatio)) +
      2 * Math.Abs(Math.Log(aspectRatio));
  }

  public static ResolutionResult SetResolution(int width, int height)
  {
    var mode = new DevMode();
    mode.Size = (short)Marshal.SizeOf(typeof(DevMode));
    if (!EnumDisplaySettings(null, EnumCurrentSettings, ref mode))
      throw new InvalidOperationException("Could not read the current display settings.");

    mode.PelsWidth = width;
    mode.PelsHeight = height;
    mode.Fields = DisplayWidth | DisplayHeight;

    var result = TrySetMode(ref mode);
    if (result == 0)
      return new ResolutionResult { Result = 0, Width = width, Height = height };

    var modes = new List<DevMode>();
    for (var index = 0; ; index++)
    {
      var availableMode = new DevMode();
      availableMode.Size = (short)Marshal.SizeOf(typeof(DevMode));
      if (!EnumDisplaySettings(null, index, ref availableMode))
        break;

      if (availableMode.PelsWidth <= 0 || availableMode.PelsHeight <= 0 ||
        (availableMode.PelsWidth == width && availableMode.PelsHeight == height))
        continue;

      availableMode.Fields = DisplayWidth | DisplayHeight;
      modes.Add(availableMode);
    }

    modes.Sort((left, right) => ModeDistance(left, width, height).CompareTo(ModeDistance(right, width, height)));
    foreach (var availableMode in modes)
    {
      var candidate = availableMode;
      result = TrySetMode(ref candidate);
      if (result == 0)
        return new ResolutionResult { Result = 0, Width = candidate.PelsWidth, Height = candidate.PelsHeight };
    }

    return new ResolutionResult { Result = result, Width = 0, Height = 0 };
  }
}
'@

$displayResult = [DesktopDisplay]::SetResolution(1500, 937)
if ($displayResult.Result -ne 0) {
  throw "Could not set the desktop resolution to 1500x937 or any supported fallback (display change result $($displayResult.Result))."
}

$voxlRelease = "https://github.com/user2351000/voxl-windows-builds/releases/download/voxl-v$voxlVersion"
Invoke-WebRequest -Uri "$voxlRelease/voxl.exe" -OutFile $voxl
$actualVoxlSha256 = (Get-FileHash -Path $voxl -Algorithm SHA256).Hash
if ($actualVoxlSha256 -ne $voxlSha256) {
  throw "The downloaded voxl.exe checksum did not match the pinned v$voxlVersion release."
}

if ($env:DESKTOP_PASSWORD) {
  $env:VOXL_PASSWORD = $env:DESKTOP_PASSWORD
} else {
  Remove-Item Env:VOXL_PASSWORD -ErrorAction SilentlyContinue
}

$processStateFile = Join-Path $temp 'windows-desktop-processes.json'
$tunnelUrlFile = Join-Path $temp 'windows-desktop-tunnel-url'
$desktopReadyFile = Join-Path $temp 'windows-desktop-ready'
$tunnelStatusFile = Join-Path $temp 'windows-desktop-tunnel-status'
$knownHostsFile = Join-Path $temp 'localhost-run-known-hosts'
$scanKeyFile = Join-Path $temp 'localhost-run-host-key.pub'
$voxlStdoutLog = Join-Path $temp 'windows-desktop-voxl.stdout.log'
$voxlStderrLog = Join-Path $temp 'windows-desktop-voxl.stderr.log'
$stdoutLog = Join-Path $temp 'windows-desktop-tunnel.stdout.log'
$stderrLog = Join-Path $temp 'windows-desktop-tunnel.stderr.log'
$tunnelDiagnosticFile = Join-Path $temp 'windows-desktop-tunnel-diagnostic.log'
Remove-Item -LiteralPath @($processStateFile, $tunnelUrlFile, $desktopReadyFile, $tunnelStatusFile, $knownHostsFile, $scanKeyFile, $voxlStdoutLog, $voxlStderrLog, $stdoutLog, $stderrLog, $tunnelDiagnosticFile) -Force -ErrorAction SilentlyContinue

$voxlProcess = $null
$tunnelProcess = $null
try {
  $voxlArgs = @('--addr=127.0.0.1', '--port=6901', '--allowed-hosts=*', '--audio-enabled=false')
  $voxlProcess = Start-Process -FilePath $voxl -ArgumentList $voxlArgs -PassThru -NoNewWindow -RedirectStandardOutput $voxlStdoutLog -RedirectStandardError $voxlStderrLog
  Wait-ForLocalPort -Port 6901 -ServiceName 'voxl'
  if ($voxlProcess.HasExited) {
    $stdout = Get-Content -LiteralPath $voxlStdoutLog -Raw -ErrorAction SilentlyContinue
    $stderr = Get-Content -LiteralPath $voxlStderrLog -Raw -ErrorAction SilentlyContinue
    throw "voxl exited with code $($voxlProcess.ExitCode). $stdout $stderr"
  }

  $browserPath = 'C:\Program Files\Google\Chrome\Application\chrome.exe'
  if ($env:DESKTOP_BROWSER -and $env:DESKTOP_BROWSER -ne 'chrome') {
    throw "Unsupported browser '$env:DESKTOP_BROWSER'. Only Chrome is supported."
  }
  if ($env:DESKTOP_BROWSER -and -not (Test-Path $browserPath)) {
    throw "Chrome is not installed at $browserPath."
  }

  $ssh = (Get-Command ssh.exe -ErrorAction Stop).Source
  $sshDirectory = Split-Path -Parent $ssh
  $sshKeyscan = Join-Path $sshDirectory 'ssh-keyscan.exe'
  $sshKeygen = Join-Path $sshDirectory 'ssh-keygen.exe'
  if (-not (Test-Path $sshKeyscan) -or -not (Test-Path $sshKeygen)) {
    throw 'The Windows OpenSSH client, ssh-keyscan, and ssh-keygen are required for localhost.run.'
  }

  $scannedHostKeys = @(& $sshKeyscan -p 22 -t ed25519 localhost.run 2>$null)
  if ($LASTEXITCODE -ne 0 -or $scannedHostKeys.Count -eq 0) {
    throw 'Could not retrieve the localhost.run SSH host key.'
  }
  $trustedHostKeys = @()
  foreach ($hostKey in $scannedHostKeys) {
    $hostKeyFields = @($hostKey -split '\s+')
    if ($hostKeyFields.Count -lt 3) {
      continue
    }
    "$($hostKeyFields[1]) $($hostKeyFields[2])" | Set-Content -LiteralPath $scanKeyFile -Encoding ascii
    $fingerprint = & $sshKeygen -lf $scanKeyFile -E sha256 2>$null
    if ($LASTEXITCODE -eq 0 -and $fingerprint -match 'SHA256:pG6qrBxubYfWa1Zadu/V0NUgjEDiBds/7e2xzte/QNM') {
      $trustedHostKeys += $hostKey
    }
  }
  if ($trustedHostKeys.Count -eq 0) {
    throw 'The localhost.run SSH host key did not match its published ED25519 fingerprint.'
  }
  $trustedHostKeys | Set-Content -LiteralPath $knownHostsFile -Encoding ascii
  Remove-Item -LiteralPath $scanKeyFile -Force -ErrorAction SilentlyContinue

  $startScript = Join-Path (Get-Location) '.github/actions/windows-desktop/start.js'
  $nodeArgs = @(
    "`"$startScript`"",
    "`"$ssh`"",
    $env:DESKTOP_AUTO_STOP_AT,
    "`"$tunnelUrlFile`"",
    "`"$desktopReadyFile`"",
    "`"$tunnelStatusFile`"",
    "`"$knownHostsFile`"",
    "`"$tunnelDiagnosticFile`""
  )
  $tunnelProcess = Start-Process `
    -FilePath 'node' `
    -ArgumentList $nodeArgs `
    -PassThru `
    -WindowStyle Hidden `
    -RedirectStandardOutput $stdoutLog `
    -RedirectStandardError $stderrLog

  $startupDeadline = [DateTime]::UtcNow.AddSeconds(60)
  $tunnelUrl = $null
  do {
    if ($tunnelProcess.HasExited) {
      $stdout = Get-Content -LiteralPath $stdoutLog -Raw -ErrorAction SilentlyContinue
      $stderr = Get-Content -LiteralPath $stderrLog -Raw -ErrorAction SilentlyContinue
      $tunnelOutput = Get-Content -LiteralPath $tunnelDiagnosticFile -Raw -ErrorAction SilentlyContinue
      throw "Desktop tunnel exited during startup with code $($tunnelProcess.ExitCode). $stdout $stderr $tunnelOutput"
    }
    if (Test-Path -LiteralPath $tunnelUrlFile) {
      $tunnelUrl = (Get-Content -LiteralPath $tunnelUrlFile -Raw).Trim()
      if ($tunnelUrl) {
        break
      }
    }
    Start-Sleep -Milliseconds 500
  } while ([DateTime]::UtcNow -lt $startupDeadline)

  if (-not $tunnelUrl) {
    $stdout = Get-Content -LiteralPath $stdoutLog -Raw -ErrorAction SilentlyContinue
    $stderr = Get-Content -LiteralPath $stderrLog -Raw -ErrorAction SilentlyContinue
    $tunnelOutput = Get-Content -LiteralPath $tunnelDiagnosticFile -Raw -ErrorAction SilentlyContinue
    if (-not $tunnelOutput) {
      $tunnelOutput = 'SSH produced no output.'
    }
    throw "The desktop link was not generated within 60 seconds. $stdout $stderr SSH output: $tunnelOutput"
  }

  if (-not $env:DESKTOP_PASSWORD) {
    $voxlOutput = @(
      Get-Content -LiteralPath $voxlStdoutLog -Raw -ErrorAction SilentlyContinue
      Get-Content -LiteralPath $voxlStderrLog -Raw -ErrorAction SilentlyContinue
    ) -join "`n"
    $tokenMatch = [regex]::Match($voxlOutput, 'https?://127\.0\.0\.1:6901/\?token=([^\s&]+)')
    if (-not $tokenMatch.Success) {
      throw 'voxl did not provide its generated login token.'
    }
    $tunnelUrl = "$tunnelUrl/?token=$([System.Uri]::EscapeDataString($tokenMatch.Groups[1].Value))"
  }

  $browserProfileDirectory = $null
  if ($env:DESKTOP_BROWSER) {
    $browserProfileDirectory = Get-BrowserProfileDirectory
  }
  [pscustomobject]@{
    TunnelProcessId = $tunnelProcess.Id
    VoxlProcessId = $voxlProcess.Id
    BrowserProfileDirectory = $browserProfileDirectory
    TunnelStatusFile = $tunnelStatusFile
    KnownHostsFile = $knownHostsFile
  } | ConvertTo-Json | Set-Content -LiteralPath $processStateFile -Encoding utf8

  Write-Host $tunnelUrl
} finally {
  if (-not (Test-Path -LiteralPath $processStateFile)) {
    if ($tunnelProcess -and -not $tunnelProcess.HasExited) {
      Stop-Process -Id $tunnelProcess.Id -Force -ErrorAction SilentlyContinue
    }
    if ($voxlProcess -and -not $voxlProcess.HasExited) {
      Stop-Process -Id $voxlProcess.Id -Force -ErrorAction SilentlyContinue
    }
  }
}
