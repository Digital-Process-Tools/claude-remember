# windows-hidden-run.ps1 (#1149)
#
# PowerShell twin of windows-hidden-run.vbs: runs a command with no visible
# console window, without depending on VBScript (which Windows is phasing
# out). lib-detach.sh tries this launcher first and falls back to the
# VBScript one when PowerShell is missing or this launch fails
# (REMEMBER_DETACH_LAUNCHER=vbs skips this one). Invoked as:
#   powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File windows-hidden-run.ps1 ARG0 ARG1 ...
# ARG0 is the executable, the rest are its own arguments. Start-Process takes
# ONE argument string, so building it with the CreateProcess quoting
# convention (the same one windows-hidden-run.vbs QuoteArg implements) is
# this script's one job.
#
# STATUS: OBSERVED by #1149's reporter on one Windows 11 machine (watched,
# and a window watcher polled every ~19 ms): no console window on this route.
function Quote-Arg([string]$arg) {
    $needQuote = ($arg.Length -eq 0) -or $arg.Contains(' ') -or $arg.Contains("`t")
    $sb = New-Object System.Text.StringBuilder
    $bs = 0
    foreach ($c in $arg.ToCharArray()) {
        if ($c -eq [char]92) {
            $bs++
        } elseif ($c -eq [char]34) {
            [void]$sb.Append([string]::new([char]92, $bs * 2 + 1)).Append([char]34)
            $bs = 0
        } else {
            if ($bs -gt 0) { [void]$sb.Append([string]::new([char]92, $bs)); $bs = 0 }
            [void]$sb.Append($c)
        }
    }
    if ($needQuote) {
        [void]$sb.Append([string]::new([char]92, $bs * 2))
        return [string][char]34 + $sb.ToString() + [char]34
    }
    [void]$sb.Append([string]::new([char]92, $bs))
    return $sb.ToString()
}

if ($args.Count -lt 1) { exit 2 }
$exe = [string]$args[0]
$parts = @()
for ($i = 1; $i -lt $args.Count; $i++) { $parts += Quote-Arg ([string]$args[$i]) }
try {
    if ($parts.Count -gt 0) {
        Start-Process -FilePath $exe -ArgumentList ($parts -join ' ') -WindowStyle Hidden
    } else {
        Start-Process -FilePath $exe -WindowStyle Hidden
    }
} catch {
    exit 1
}
exit 0
