#
# chosts.ps1 - terminal switchboard for the hosts file.
# PowerShell port of chosts (Windows PowerShell 5.1 and PowerShell 7).
#
# Copyright (c) 2026 Giuseppe Pace - MIT License (see LICENSE).
# Written with the assistance of Claude (Anthropic).
#
# This file must stay pure ASCII: Windows PowerShell 5.1 reads scripts without
# a BOM as ANSI, so non-ASCII symbols are built from code points below.

$script:Sym = @{
    Group   = [string][char]0x25BE
    KeyUp   = [string][char]0x2191
    KeyDown = [string][char]0x2193
    Dash    = [string][char]0x2014
    Dot     = [string][char]0x00B7
}

# ---------------- UTILITIES ----------------

# Truncates or pads Text to exactly Width characters.
function Format-Fit([string]$Text, [int]$Width, [ValidateSet('l', 'r')][string]$Align) {
    if ($Text.Length -gt $Width) { $Text = $Text.Substring(0, $Width) }
    if ($Align -eq 'r') { return $Text.PadLeft($Width) }
    return $Text.PadRight($Width)
}

# Text from the hosts file ends up on the terminal: C0, DEL and C1 controls
# could drive it (escape sequences), so they are dropped; TAB becomes a space.
function Remove-ControlChar([string]$Text) {
    $t = $Text.Replace("`t", ' ')
    return [regex]::Replace($t, '[\u0000-\u001F\u007F\u0080-\u009F]', '')
}

# ---------------- START ----------------

function Start-Chosts([object[]]$Arguments) {
    return 0
}

if ($MyInvocation.InvocationName -ne '.') { exit (Start-Chosts $args) }
