# Test for AUD-9013: exit.txt must hold ffmpeg's own exit code.
# Runs the command the probe builds (not the scheduled task) with a stub ffmpeg.
# Usage: powershell -File test_nvenc_probe.ps1 <repo-dir>
param([string]$Repo)
$ErrorActionPreference = 'Stop'
$work = Join-Path $env:TEMP ("nvenc-test-" + [guid]::NewGuid())
New-Item -ItemType Directory $work | Out-Null
$fake = Join-Path $work 'ffmpeg.exe'
Add-Type -OutputType ConsoleApplication -OutputAssembly $fake -TypeDefinition @'
public static class P { public static int Main(string[] a) {
    return int.Parse(System.Environment.GetEnvironmentVariable("FAKE_EXIT")); } }
'@

$src = Get-Content (Join-Path $Repo 'ffmpeg-verify\probe-nvenc-session0.ps1') -Raw
$ProbeDir = $work; $ffmpeg = $fake
$output = Join-Path $work 'out.mp4'; $logFile = Join-Path $work 'log.txt'; $exitFile = Join-Path $work 'exit.txt'

# Take the code between the stale-file loop and the task registration: it builds the command.
$start = $src.IndexOf('$wrapper ='); if ($start -lt 0) { $start = $src.IndexOf('$inner =') }
$end = $src.IndexOf('if (Get-ScheduledTask')
Invoke-Expression $src.Substring($start, $end - $start)
$actionArg = if (Test-Path variable:wrapper) { '/c "' + $wrapper + '"' } else { '/c ' + $inner }

$fails = 0
foreach ($code in 3, 0) {
    Remove-Item $exitFile -ErrorAction SilentlyContinue
    $env:FAKE_EXIT = "$code"
    # Same call shape as the task: cmd.exe with the action's argument string, passed raw.
    $psi = New-Object System.Diagnostics.ProcessStartInfo 'cmd.exe', $actionArg
    $psi.UseShellExecute = $false
    [System.Diagnostics.Process]::Start($psi).WaitForExit()
    $got = "$(Get-Content $exitFile -ErrorAction SilentlyContinue | Select-Object -First 1)".Trim()
    if ($got -eq "$code") { Write-Host "PASS: ffmpeg exit $code -> exit.txt $got" }
    else { Write-Host "FAIL: ffmpeg exit $code -> exit.txt '$got'"; $fails++ }
}
Remove-Item $work -Recurse -Force
Write-Host "failures: $fails"
exit [int]($fails -gt 0)
