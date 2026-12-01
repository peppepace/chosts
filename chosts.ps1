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

# Compiled once: the parser runs these for every line of the file, and a
# function call costs far more than the match on Windows PowerShell 5.1.
$script:ControlRx = [regex]'[\u0000-\u001F\u007F\u0080-\u009F]'
$script:SepChars = [char[]](' ', "`t", "`n")
# A dotted quad with octets up to 255, or hexadecimal groups with at least two
# colons and an optional zone (fe80::1%lo0).
$ipPattern = '(?:(?:25[0-5]|2[0-4][0-9]|[01]?[0-9]{1,2})(?:\.(?:25[0-5]|2[0-4][0-9]|[01]?[0-9]{1,2})){3}' +
    '|(?=[^: \t\n]*:[^: \t\n]*:)[0-9A-Fa-f:.]+(?:%[A-Za-z0-9._-]+)?)'
# Letters, digits, '_', '.' and '-'; it cannot start with '.' or '-'.
$hostPattern = '[A-Za-z0-9_][A-Za-z0-9_.-]*'
$script:IpRx = [regex]"^$ipPattern\z"
$script:HostRx = [regex]"^$hostPattern\z"
# A whole entry body: an address and at least one name, split on space, tab
# and newline; one match tells the line is an entry.
$script:EntryRx = [regex]"^$ipPattern(?:[ \t\n]+$hostPattern)+[ \t\n]*\z"
$script:Utf8Lenient = [Text.UTF8Encoding]::new($false, $false)

# Text from the hosts file ends up on the terminal: C0, DEL and C1 controls
# could drive it (escape sequences), so they are dropped; TAB becomes a space.
function Remove-ControlChar([string]$Text) {
    return $script:ControlRx.Replace($Text.Replace("`t", ' '), '')
}

# ---------------- THE FILE ----------------

# A line of the file. A class, not a custom object: creating and updating
# 20,000 of them is several times faster.
class HostsLine {
    [byte[]]$Raw
    [string]$Kind = 'o'
    [bool]$Orig
    [bool]$On
    [int]$BodyStart
    [bool]$HasCr
    [string]$Ip = ''
    [string]$Names = ''
    [string]$Comment = ''
    [bool]$Prot
    [int]$Block = -1
    [bool]$Added

    HostsLine([byte[]]$Raw, [bool]$Added) {
        $this.Raw = $Raw
        $this.Added = $Added
    }
}

# Same as the bash [[:space:]] set for ASCII text.
$script:WsChars = [char[]](' ', "`t", "`n", "`v", "`f", "`r")

# Names that mark an entry as a system one (cannot be removed or edited).
$script:ProtectedNames = @(
    'localhost', 'localhost.localdomain', 'broadcasthost', 'ip6-localhost', 'ip6-loopback',
    'ip6-localnet', 'ip6-mcastprefix', 'ip6-allnodes', 'ip6-allrouters'
)

# Case-sensitive, like the -ccontains it replaces; Names is space-separated.
$script:ProtectedRx = [regex]('(?:^| )(?:' + (($script:ProtectedNames | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(?: |\z)')

function Test-IpAddress([string]$Text) { return $script:IpRx.IsMatch($Text) }

function Test-HostName([string]$Text) { return $script:HostRx.IsMatch($Text) }

# Classifies lines, each given as bytes without the final LF:
#   "1.2.3.4 name [name...] [# comment]"   -> enabled entry
#   "# 1.2.3.4 name [name...]"             -> disabled entry
#   any other comment                      -> comment (a possible group title)
#   anything else (blank, unparsable)      -> left alone
# One call for the whole list: a function call costs more than the parsing of a
# line on Windows PowerShell 5.1, and a hosts file can have tens of thousands.
function ConvertTo-HostsLineList([object[]]$Raws, [bool]$Added) {
    $result = New-Object 'System.Collections.Generic.List[object]'
    # Script variables are read once: every lookup counts at this volume.
    $utf8 = $script:Utf8Lenient; $ws = $script:WsChars; $controlRx = $script:ControlRx
    $entryRx = $script:EntryRx; $sep = $script:SepChars; $protectedRx = $script:ProtectedRx
    foreach ($Raw in $Raws) {
        $line = [HostsLine]::new($Raw, $Added)

        $result.Add($line)
        # "break" leaves this one-pass loop: the line is left as classified so far.
        do {
            $len = $Raw.Length
            if ($len -gt 0 -and $Raw[$len - 1] -eq 13) {
                $line.HasCr = $true
                $len--
            }
            # Invalid bytes become U+FFFD; the bytes in Raw are never rewritten from this text.
            $text = $utf8.GetString($Raw, 0, $len)

            $body = $text.TrimStart($ws)
            if ($body.Length -eq 0) { break }
            $start = $text.Length - $body.Length
            $on = $true
            if ($body[0] -eq '#') {
                $on = $false
                $body = $body.TrimStart('#').TrimStart($ws)
                $start = $text.Length - $body.Length
                $line.Kind = 'c'
                $line.Comment = $controlRx.Replace($body.Replace("`t", ' '), '')
                if ($body.Length -eq 0) { break }
            }

            $hash = $body.IndexOf([char]35)
            $main = $body
            $cmt = ''
            if ($hash -ge 0) {
                $main = $body.Substring(0, $hash)
                $cmt = $body.Substring($hash + 1).TrimStart($ws)
            }
            if (-not $entryRx.IsMatch($main)) { break }
            $tok = $main.Split($sep, [StringSplitOptions]::RemoveEmptyEntries)

            $line.Kind = 'e'
            $line.Orig = $on
            $line.On = $on
            $line.BodyStart = $start
            # Address and names passed the checks above, so they hold no control characters.
            $line.Ip = $tok[0]
            if ($tok.Length -eq 2) { $line.Names = $tok[1] }
            else { $line.Names = [string]::Join(' ', $tok, 1, $tok.Length - 1) }
            # a disabled entry first got its whole body as a comment text: reassign it
            if ($cmt.Length -gt 0) { $line.Comment = $controlRx.Replace($cmt.Replace("`t", ' '), '') }
            else { $line.Comment = '' }
            if ($protectedRx.IsMatch($line.Names)) { $line.Prot = $true }
        } while ($false)
    }
    return , $result
}

function ConvertTo-HostsLine([byte[]]$Raw, [bool]$Added) {
    return (ConvertTo-HostsLineList @(, $Raw) $Added)[0]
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
    $raws = New-Object 'System.Collections.Generic.List[object]'
    while ($pos -lt $Bytes.Length) {
        $end = [Array]::IndexOf($Bytes, [byte]10, $pos)
        if ($end -lt 0) { $end = $Bytes.Length }
        $raw = [byte[]]::new($end - $pos)
        [Array]::Copy($Bytes, $pos, $raw, 0, $raw.Length)
        $raws.Add($raw)
        $pos = $end + 1
    }
    $lines = ConvertTo-HostsLineList $raws.ToArray() $false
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
function ConvertTo-LineBytes([object]$Line) {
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
    $hash = $Text.IndexOf([char]35)
    $main = $Text
    $cmt = ''
    if ($hash -ge 0) {
        $main = $Text.Substring(0, $hash)
        $cmt = $Text.Substring($hash + 1).Trim($script:WsChars)
    }
    $tok = $main.Split($script:SepChars, [StringSplitOptions]::RemoveEmptyEntries)
    if ($tok.Length -lt 2) {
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

# ---------------- THE LIST ----------------

# Parses the groups again after lines were added or removed. The state of each
# entry lives in its line, so it is kept as it is.
function Update-Titles([hashtable]$Doc) {
    $Doc.Titles = Update-Blocks $Doc.Lines
}

# The rows on screen: every group with at least one entry passing the filter
# gets a header row followed by those entries. The counters ignore the filter.
function Get-View([hashtable]$Doc, [string]$Filter) {
    $rows = New-Object 'System.Collections.Generic.List[object]'
    $blockN = New-Object 'int[]' $Doc.Titles.Count
    $blockOn = New-Object 'int[]' $Doc.Titles.Count
    $view = @{ Total = 0; On = 0; Pending = 0; MaxIp = 7; MaxNames = 9; HaveComment = $false }
    $prev = -1
    $cmp = [StringComparison]::OrdinalIgnoreCase
    for ($i = 0; $i -lt $Doc.Lines.Count; $i++) {
        $l = $Doc.Lines[$i]
        if ($l.Kind -ne 'e') { continue }
        $b = $l.Block
        $view.Total++
        $blockN[$b]++
        if ($l.On) { $view.On++; $blockOn[$b]++ }
        if ($l.Added -or $l.On -ne $l.Orig) { $view.Pending++ }
        if ($Filter.Length -gt 0) {
            if ($l.Names.IndexOf($Filter, $cmp) -lt 0 -and $l.Ip.IndexOf($Filter, $cmp) -lt 0 -and
                $l.Comment.IndexOf($Filter, $cmp) -lt 0 -and $Doc.Titles[$b].IndexOf($Filter, $cmp) -lt 0) { continue }
        }
        if ($b -ne $prev) {
            $rows.Add(@{ Kind = 'g'; Index = $b })
            $prev = $b
        }
        $rows.Add(@{ Kind = 'e'; Index = $i })
        if ($l.Ip.Length -gt $view.MaxIp) { $view.MaxIp = $l.Ip.Length }
        if ($l.Names.Length -gt $view.MaxNames) { $view.MaxNames = $l.Names.Length }
        if ($l.Comment.Length -gt 0 -or $l.Prot) { $view.HaveComment = $true }
    }
    $view.Rows = $rows.ToArray()
    $view.BlockN = $blockN
    $view.BlockOn = $blockOn
    return $view
}

# The selection follows the row it was on (its key), not its position.
function Select-Row([object[]]$Rows, [string]$CurKey, [int]$Selected) {
    $found = $false
    if ($CurKey.Length -gt 0) {
        for ($k = 0; $k -lt $Rows.Count; $k++) {
            if ("$($Rows[$k].Kind)$($Rows[$k].Index)" -ceq $CurKey) { $Selected = $k; $found = $true; break }
        }
    }
    if ($Selected -gt $Rows.Count - 1) { $Selected = $Rows.Count - 1 }
    if ($Selected -lt 0) { $Selected = 0 }
    if (-not $found) {
        $CurKey = ''
        if ($Rows.Count -gt 0) { $CurKey = "$($Rows[$Selected].Kind)$($Rows[$Selected].Index)" }
    }
    return @{ Selected = $Selected; CurKey = $CurKey }
}

# ---------------- ACTIONS ----------------

# On an entry: flips it. On a group row: acts on the entries of the group that
# are on screen (those passing the filter), system entries excluded; if any of
# them is on they are all turned off, otherwise all on. Returns a message or ''.
function Invoke-Toggle([hashtable]$Doc, [object[]]$Rows, [int]$Selected, [scriptblock]$Confirm) {
    if ($Rows.Count -eq 0) { return '' }
    $row = $Rows[$Selected]
    if ($row.Kind -eq 'e') {
        $l = $Doc.Lines[$row.Index]
        if ($l.Prot -and $l.On) {
            if (-not (& $Confirm "'$($l.Names)' is a system entry: disable it anyway?")) { return '' }
        }
        $l.On = -not $l.On
        return ''
    }
    $members = New-Object 'System.Collections.Generic.List[object]'
    $any = $false
    foreach ($r in $Rows) {
        if ($r.Kind -ne 'e') { continue }
        $l = $Doc.Lines[$r.Index]
        if ($l.Block -eq $row.Index -and -not $l.Prot) {
            $members.Add($l)
            if ($l.On) { $any = $true }
        }
    }
    foreach ($l in $members) { $l.On = -not $any }
    if ($members.Count -eq 0) { return 'this group has only system entries: toggle them one by one' }
    return ''
}

# Drops the added lines and puts every entry back to its state on disk.
function Undo-Changes([hashtable]$Doc) {
    [void]$Doc.Lines.RemoveAll([Predicate[object]]{ param($l) $l.Added })
    foreach ($l in $Doc.Lines) { $l.On = $l.Orig }
    Update-Titles $Doc
}

# Inserts the line after the selected entry, or at the end of the selected
# group so that it joins that group; at the end of the file if the list is
# empty. Returns the index of the new line.
function Add-Entry([hashtable]$Doc, [object[]]$Rows, [int]$Selected, [object]$Line) {
    $p = $Doc.Lines.Count
    if ($Rows.Count -gt 0) {
        $row = $Rows[$Selected]
        if ($row.Kind -eq 'e') {
            $p = $row.Index + 1
        }
        else {
            for ($i = 0; $i -lt $Doc.Lines.Count; $i++) {
                $l = $Doc.Lines[$i]
                if ($l.Kind -eq 'e' -and $l.Block -eq $row.Index) { $p = $i + 1 }
            }
        }
    }
    $Doc.Lines.Insert($p, $Line)
    Update-Titles $Doc
    return $p
}

# Removes the selected entry, but only if it was added in this session. Entries
# already in the file are never deleted: they are disabled instead.
function Remove-AddedEntry([hashtable]$Doc, [object[]]$Rows, [int]$Selected) {
    if ($Rows.Count -eq 0) { return '' }
    $row = $Rows[$Selected]
    if ($row.Kind -ne 'e' -or -not $Doc.Lines[$row.Index].Added) {
        return 'only entries added in this session (marked +) can be removed: disable this one instead'
    }
    $Doc.Lines.RemoveAt($row.Index)
    Update-Titles $Doc
    return 'new entry removed'
}

# ---------------- START ----------------

function Start-Chosts([object[]]$Arguments) {
    return 0
}

if ($MyInvocation.InvocationName -ne '.') { exit (Start-Chosts $args) }
