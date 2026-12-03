# KvmFollow - runs KvmFollow.cs inside PowerShell (no exe needed).
#
#   .\KvmFollow.ps1              start the tray app (stays running)
#   .\KvmFollow.ps1 --status     show devices, mouse channel and monitor input (changes nothing)
#   .\KvmFollow.ps1 --switch     do the configured switch now
#   .\KvmFollow.ps1 --mouse 2    send the mouse to Easy-Switch channel 2
#   .\KvmFollow.ps1 --input 0x11 switch the monitor input
#
# Keep KvmFollow.cs and config.ini in the same folder as this script.

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Add-Type -TypeDefinition (Get-Content -Raw (Join-Path $here 'KvmFollow.cs')) -ReferencedAssemblies System.Windows.Forms, System.Drawing

[Config]::Dir = $here
[Config]::LaunchCommand = 'powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $MyInvocation.MyCommand.Path + '"'

$cli = [string[]]@()
if ($args.Count -gt 0) { $cli = [string[]]$args }
try { exit [Program]::Run($cli) }
catch {
    Add-Content (Join-Path $here 'KvmFollow.log') ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff') + "  CRASH: $_")
    exit 1
}
