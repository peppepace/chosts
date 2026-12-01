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

# ---------------- THE FILE ----------------

# Same as the bash [[:space:]] set for ASCII text.
$script:WsChars = [char[]](' ', "`t", "`n", "`v", "`f", "`r")

# Names that mark an entry as a system one (cannot be removed or edited).
$script:ProtectedNames = @(
    'localhost', 'localhost.localdomain', 'broadcasthost', 'ip6-localhost', 'ip6-loopback',
    'ip6-localnet', 'ip6-mcastprefix', 'ip6-allnodes', 'ip6-allrouters'
)

# A dotted quad with octets up to 255, or hexadecimal groups with at least two
# colons and an optional zone (fe80::1%lo0).
function Test-IpAddress([string]$Text) {
    $m = [regex]::Match($Text, '^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\z')
    if ($m.Success) {
        for ($i = 1; $i -le 4; $i++) {
            if ([int]$m.Groups[$i].Value -gt 255) { return $false }
        }
        return $true
    }
    if (-not [regex]::IsMatch($Text, '^[0-9A-Fa-f:.]+(%[A-Za-z0-9._-]+)?\z')) { return $false }
    return ($Text.Split(':').Count - 1) -ge 2
}

# Letters, digits, '_', '.' and '-'; it cannot start with '.' or '-'.
function Test-HostName([string]$Text) {
    return [regex]::IsMatch($Text, '^[A-Za-z0-9_][A-Za-z0-9_.-]*\z')
}

# Classifies one line, given as bytes without the final LF:
#   "1.2.3.4 name [name...] [# comment]"   -> enabled entry
#   "# 1.2.3.4 name [name...]"             -> disabled entry
#   any other comment                      -> comment (a possible group title)
#   anything else (blank, unparsable)      -> left alone
function ConvertTo-HostsLine([byte[]]$Raw, [bool]$Added) {
    $line = [pscustomobject]@{
        Raw = $Raw; Kind = 'o'; Orig = $false; On = $false; BodyStart = 0; HasCr = $false
        Ip = ''; Names = ''; Comment = ''; Prot = $false; Block = -1; Added = $Added
    }
    $len = $Raw.Length
    if ($len -gt 0 -and $Raw[$len - 1] -eq 13) {
        $line.HasCr = $true
        $len--
    }
    # Invalid bytes become U+FFFD; the bytes in Raw are never rewritten from this text.
    $text = [Text.UTF8Encoding]::new($false, $false).GetString($Raw, 0, $len)

    $body = $text.TrimStart($script:WsChars)
    if ($body.Length -eq 0) { return $line }
    $start = $text.Length - $body.Length
    $on = $true
    if ($body[0] -eq '#') {
        $on = $false
        $body = $body.TrimStart('#').TrimStart($script:WsChars)
        $start = $text.Length - $body.Length
        $line.Kind = 'c'
        $line.Comment = Remove-ControlChar $body
        if ($body.Length -eq 0) { return $line }
    }

    $hash = $body.IndexOf('#')
    $main = $body
    $cmt = ''
    if ($hash -ge 0) {
        $main = $body.Substring(0, $hash)
        $cmt = $body.Substring($hash + 1).TrimStart($script:WsChars)
    }
    $tok = @([regex]::Matches($main, '[^ \t\n]+') | ForEach-Object { $_.Value })
    if ($tok.Count -lt 2) { return $line }
    if (-not (Test-IpAddress $tok[0])) { return $line }
    for ($i = 1; $i -lt $tok.Count; $i++) {
        if (-not (Test-HostName $tok[$i])) { return $line }
    }

    $line.Kind = 'e'
    $line.Orig = $on
    $line.On = $on
    $line.BodyStart = $start
    $line.Ip = Remove-ControlChar $tok[0]
    $line.Names = Remove-ControlChar ($tok[1..($tok.Count - 1)] -join ' ')
    $line.Comment = Remove-ControlChar $cmt
    foreach ($n in $tok[1..($tok.Count - 1)]) {
        if ($script:ProtectedNames -ccontains $n) { $line.Prot = $true }
    }
    return $line
}

# Groups: a run of consecutive entries. Its title is the first comment with
# some text in the run of comment lines right above it, if there is one.
# Sets Block on every line and returns the titles.
function Update-Blocks([Collections.Generic.List[object]]$Lines) {
    $titles = New-Object System.Collections.Generic.List[string]
    $trim = [char[]]('-', '=', '*', ':', '#') + $script:WsChars
    $b = -1
    $inBlock = $false
    $inComment = $false
    $title = ''
    foreach ($l in $Lines) {
        $l.Block = -1
        switch ($l.Kind) {
            'e' {
                if (-not $inBlock) {
                    $b++
                    $inBlock = $true
                    # decorations around the title ("=== web ===", "web:") are dropped
                    $titles.Add($title.Trim($trim))
                }
                $l.Block = $b
                $inComment = $false
                $title = ''
            }
            'c' {
                $inBlock = $false
                if (-not $inComment) { $inComment = $true; $title = '' }
                if ($title.Length -eq 0 -and $l.Comment.Length -gt 0) { $title = $l.Comment }
            }
            default {
                $inBlock = $false
                $inComment = $false
                $title = ''
            }
        }
    }
    return , [string[]]$titles.ToArray()
}

# Builds the document from the bytes of the file. Lines keep their own bytes
# (CR included); the BOM is kept apart.
function ConvertFrom-HostsBytes([byte[]]$Bytes, [string]$Path) {
    $bom = [byte[]]@()
    $pos = 0
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
        $bom = [byte[]]$Bytes[0..2]
        $pos = 3
    }
    $lines = New-Object 'System.Collections.Generic.List[object]'
    while ($pos -lt $Bytes.Length) {
        $end = [Array]::IndexOf($Bytes, [byte]10, $pos)
        if ($end -lt 0) { $end = $Bytes.Length }
        $raw = New-Object byte[] ($end - $pos)
        [Array]::Copy($Bytes, $pos, $raw, 0, $raw.Length)
        $lines.Add((ConvertTo-HostsLine $raw $false))
        $pos = $end + 1
    }
    # An empty file gets the Windows convention.
    if ($lines.Count -eq 0 -or $lines[0].HasCr) { $eol = [byte[]](13, 10) } else { $eol = [byte[]](10) }
    $titles = Update-Blocks $lines
    return @{ Path = $Path; Bom = $bom; Lines = $lines; Titles = $titles; Eol = $eol; Loaded = $Bytes }
}

# The document read from disk, or $null if the file cannot be read.
function Read-HostsDocument([string]$Path) {
    try { $bytes = [IO.File]::ReadAllBytes($Path) }
    catch { return $null }
    return ConvertFrom-HostsBytes $bytes $Path
}

function Test-SameBytes([byte[]]$A, [byte[]]$B) {
    if ($A.Length -ne $B.Length) { return $false }
    for ($i = 0; $i -lt $A.Length; $i++) {
        if ($A[$i] -ne $B[$i]) { return $false }
    }
    return $true
}

# The bytes to write for one line, without its terminator. A line whose state
# did not change is returned exactly as it was read; a changed or added entry
# is its body, with or without a leading "# ", and keeps its carriage return.
function ConvertTo-LineBytes([pscustomobject]$Line) {
    if ($Line.Kind -ne 'e') { return ,$Line.Raw }
    if (-not $Line.Added -and $Line.On -eq $Line.Orig) { return ,$Line.Raw }
    $end = $Line.Raw.Length
    if ($Line.HasCr) { $end-- }
    $out = New-Object 'System.Collections.Generic.List[byte]'
    if (-not $Line.On) { $out.AddRange([byte[]](35, 32)) }
    for ($i = $Line.BodyStart; $i -lt $end; $i++) { $out.Add($Line.Raw[$i]) }
    if ($Line.HasCr) { $out.Add(13) }
    return ,$out.ToArray()
}

# The whole file: BOM, then every line with its terminator. A loaded line keeps
# its own ending (its CR is already in Raw), so only the last loaded line of a
# file without a final LF, and the added lines, take the file's ending.
function ConvertTo-HostsBytes([hashtable]$Doc) {
    $lastLoaded = -1
    for ($i = 0; $i -lt $Doc.Lines.Count; $i++) {
        if (-not $Doc.Lines[$i].Added) { $lastLoaded = $i }
    }
    $loaded = [byte[]]$Doc.Loaded
    $noFinalLf = $loaded.Length -gt 0 -and $loaded[$loaded.Length - 1] -ne 10
    $out = New-Object 'System.Collections.Generic.List[byte]'
    $out.AddRange([byte[]]$Doc.Bom)
    for ($i = 0; $i -lt $Doc.Lines.Count; $i++) {
        $line = $Doc.Lines[$i]
        $out.AddRange([byte[]](ConvertTo-LineBytes $line))
        $ownEnding = -not $line.Added -and -not ($i -eq $lastLoaded -and $noFinalLf -and -not $line.HasCr)
        if ($ownEnding) { $out.Add(10) } else { $out.AddRange([byte[]]$Doc.Eol) }
    }
    return ,$out.ToArray()
}

# A new entry from "ADDRESS name [name...] [# comment]", or the reason why not.
function New-EntryLine([string]$Text) {
    $hash = $Text.IndexOf('#')
    $main = $Text
    $cmt = ''
    if ($hash -ge 0) {
        $main = $Text.Substring(0, $hash)
        $cmt = $Text.Substring($hash + 1).Trim($script:WsChars)
    }
    $tok = @([regex]::Matches($main, '[^ \t\n]+') | ForEach-Object { $_.Value })
    if ($tok.Count -lt 2) {
        return @{ Line = $null; Error = 'not added: type an address followed by at least one name' }
    }
    if (-not (Test-IpAddress $tok[0])) {
        return @{ Line = $null; Error = "not added: '$($tok[0])' is not a valid IPv4 or IPv6 address" }
    }
    for ($i = 1; $i -lt $tok.Count; $i++) {
        if (-not (Test-HostName $tok[$i])) {
            return @{ Line = $null; Error = "not added: '$($tok[$i])' is not a valid host name" }
        }
    }
    $text = $tok[0] + "`t" + ($tok[1..($tok.Count - 1)] -join ' ')
    if ($cmt.Length -gt 0) { $text += "  # $cmt" }
    $raw = [Text.UTF8Encoding]::new($false).GetBytes($text)
    return @{ Line = (ConvertTo-HostsLine $raw $true); Error = '' }
}

# ---------------- START ----------------

function Start-Chosts([object[]]$Arguments) {
    return 0
}

if ($MyInvocation.InvocationName -ne '.') { exit (Start-Chosts $args) }
