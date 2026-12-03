#
# chosts.ps1 - terminal switchboard for the hosts file.
# PowerShell port of chosts (Windows PowerShell 5.1 and PowerShell 7).
#
# Copyright (c) 2026 Giuseppe Pace - MIT License (see LICENSE).
# Written with the assistance of Claude (Anthropic).
#
# This file must stay pure ASCII: Windows PowerShell 5.1 reads scripts without
# a BOM as ANSI, so non-ASCII symbols are built from code points below.

# Same version as the bash script: keep the two in step.
$script:ChostsVersion = '1.0.0'
# The name of this file, so that a renamed copy reports its own name.
$script:Self = [IO.Path]::GetFileName($PSCommandPath)

$script:Sym = @{
    Group   = [string][char]0x25BE
    KeyUp   = [string][char]0x2191
    KeyDown = [string][char]0x2193
    Dash    = [string][char]0x2014
    Dot     = [string][char]0x00B7
}

# ---------------- UTILITIES ----------------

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

# The last element of a path, for messages. Split by hand: GetFileName throws
# on characters that are invalid in a path (Windows PowerShell 5.1).
function Get-FileName([string]$Path) {
    return $Path.Substring($Path.LastIndexOfAny([char[]]'\/') + 1)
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

    # An entry waits for w when it was added or its state differs from the file.
    [bool] IsPending() {
        return $this.Kind -eq 'e' -and ($this.Added -or $this.On -ne $this.Orig)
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

# The file read again, like load_file in the bash version: when it cannot be
# read, the old lines are dropped all the same and the document is empty.
# Read tells which of the two happened.
function Get-ReloadedDocument([string]$Path) {
    $doc = Read-HostsDocument $Path
    if ($null -ne $doc) { return @{ Doc = $doc; Read = $true } }
    return @{ Doc = (ConvertFrom-HostsBytes ([byte[]]@()) $Path); Read = $false }
}

# The previous version of the file is kept next to it under this name.
function Get-BackupPath([string]$Path) {
    return "$Path.chosts.bak"
}

function Test-SameBytes([byte[]]$A, [byte[]]$B) {
    if ($A.Length -ne $B.Length) { return $false }
    for ($i = 0; $i -lt $A.Length; $i++) {
        if ($A[$i] -ne $B[$i]) { return $false }
    }
    return $true
}

# The bytes of an entry that was added or whose state changed, without its
# terminator: its body to the end of Raw (carriage return included), with or
# without a leading "# ".
function ConvertTo-LineBytes([object]$Line) {
    $prefix = 0
    if (-not $Line.On) { $prefix = 2 }
    $len = $Line.Raw.Length - $Line.BodyStart
    $out = [byte[]]::new($prefix + $len)
    if ($prefix -gt 0) { $out[0] = 35; $out[1] = 32 }
    [Array]::Copy($Line.Raw, $Line.BodyStart, $out, $prefix, $len)
    return ,$out
}

# The whole file: BOM, then every line with its terminator. Only an entry that
# was added or whose state changed is rebuilt; every other line is written as
# it was read, with no function call: a file can have tens of thousands of
# lines. A loaded line keeps its own ending (its CR is already in Raw), so only
# the last loaded line of a file without a final LF, and the added lines, take
# the file's ending.
function ConvertTo-HostsBytes([hashtable]$Doc) {
    $lines = $Doc.Lines
    $lastLoaded = -1
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        if (-not $lines[$i].Added) { $lastLoaded = $i; break }
    }
    [byte[]]$loaded = $Doc.Loaded
    $noFinalLf = $loaded.Length -gt 0 -and $loaded[$loaded.Length - 1] -ne 10
    [byte[]]$bom = $Doc.Bom
    [byte[]]$eol = $Doc.Eol
    $out = New-Object IO.MemoryStream
    $out.Write($bom, 0, $bom.Length)
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $raw = $line.Raw
        # Same rule as HostsLine.IsPending(), inlined: a method call per line costs 27-64% on 5.1 for 20k-line files
        if ($line.Kind -eq 'e' -and ($line.Added -or $line.On -ne $line.Orig)) { $raw = ConvertTo-LineBytes $line }
        $out.Write($raw, 0, $raw.Length)
        if ($line.Added -or ($i -eq $lastLoaded -and $noFinalLf -and -not $line.HasCr)) { $out.Write($eol, 0, $eol.Length) }
        else { $out.WriteByte(10) }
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
        # Same rule as HostsLine.IsPending(), inlined: a method call per line costs 27-64% on 5.1 for 20k-line files (Kind was checked above)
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

# ---------------- DRAWING ----------------

$script:Esc = [string][char]27
$script:Reset = $script:Esc + '[0m'
$script:Bold = $script:Esc + '[1m'
$script:Dim = $script:Esc + '[2m'
$script:FgBlack = $script:Esc + '[30m'
$script:FgRed = $script:Esc + '[31m'
$script:FgGreen = $script:Esc + '[32m'
$script:FgYellow = $script:Esc + '[33m'
$script:FgWhite = $script:Esc + '[97m'
$script:BgGreen = $script:Esc + '[42m'
$script:BgRed = $script:Esc + '[41m'
$script:BgCyan = $script:Esc + '[46m'
$script:ClrEol = $script:Esc + '[K'
# Around every screen update: autowrap off (a line that is too long is clipped
# instead of scrolling the screen) and synchronized output (mode 2026; terminals
# that do not know it ignore the sequence).
$script:FrameBegin = $script:Esc + '[?2026h' + $script:Esc + '[?7l'
$script:FrameEnd = $script:Esc + '[?7h' + $script:Esc + '[?2026l'
$script:MsgTtl = 6

# Footer entries in priority order: on narrow terminals only the first ones
# that fit on the line are shown.
$script:FootItems = @('?', 'Help', 'q', 'Quit', 'Space', 'Toggle', 'a', 'Add', 'w', 'Write', 'u', 'Undo', '/', 'Filter', 'r', 'Reload')

# The first Count characters of Text; a negative count gives an empty string.
function Get-Head([string]$Text, [int]$Count) {
    if ($Count -le 0) { return '' }
    if ($Text.Length -gt $Count) { return $Text.Substring(0, $Count) }
    return $Text
}

# Text truncated or padded to exactly Width characters. A column can get a
# negative width on a tiny terminal: it becomes empty instead of throwing.
function Format-Cell([string]$Text, [int]$Width) {
    if ($Width -lt 0) { $Width = 0 }
    if ($Text.Length -gt $Width) { $Text = $Text.Substring(0, $Width) }
    return $Text.PadRight($Width)
}

# The footer, at most Width columns wide. While the filter or the new entry is
# being typed it shows the input field. The typed text comes from the user, so
# it is cleaned like the text of the file.
function Format-Footer([hashtable]$S, [int]$Width) {
    $sb = New-Object System.Text.StringBuilder
    if ($S.AddEdit) {
        # the end of the text stays visible when it is longer than the line
        $need = [Math]::Max(1, $Width - 39)
        $k = Remove-ControlChar ([string]$S.AddText)
        if ($k.Length -gt $need) { $k = $k.Substring($k.Length - $need) }
        [void]$sb.Append($script:Bold).Append(' New entry: ').Append($script:Reset).Append($k)
        [void]$sb.Append($script:BgCyan).Append(' ').Append($script:Reset)
        [void]$sb.Append('  ').Append($script:Dim).Append('Enter: add   ESC: cancel').Append($script:Reset)
        return $sb.ToString()
    }
    if ($S.FilterEdit) {
        $need = [Math]::Max(1, $Width - 38)
        $k = Get-Head (Remove-ControlChar ([string]$S.Filter)) $need
        [void]$sb.Append($script:Bold).Append(' Filter: ').Append($script:Reset).Append($k)
        [void]$sb.Append($script:BgCyan).Append(' ').Append($script:Reset)
        [void]$sb.Append('  ').Append($script:Dim).Append('Enter: apply   ESC: cancel').Append($script:Reset)
        return $sb.ToString()
    }
    $used = 0
    for ($i = 0; $i -lt $script:FootItems.Count; $i += 2) {
        $k = $script:FootItems[$i]
        $l = $script:FootItems[$i + 1]
        $need = $k.Length + $l.Length + 3
        if ($used + $need -gt $Width - 1) { break }
        [void]$sb.Append($script:Bold).Append($script:FgWhite).Append($k).Append($script:Reset)
        [void]$sb.Append($script:BgCyan).Append($script:FgBlack).Append(' ').Append($l).Append(' ').Append($script:Reset).Append(' ')
        $used += $need
    }
    return $sb.ToString()
}

# The screen as one string per line, at most Height of them. It only updates
# $S.Offset: the caller decides when a message has expired.
function New-Frame([hashtable]$S, [int]$Width, [int]$Height, [datetime]$Now) {
    $cols = [Math]::Max($Width, 40)
    $visible = [Math]::Max(1, $Height - 4)
    $view = $S.View
    $rows = $view.Rows
    $count = $rows.Count
    $doc = $S.Doc

    # constraints on the selection and on the scroll window
    $selected = [int]$S.Selected
    if ($count -gt 0) {
        $selected = [Math]::Max(0, [Math]::Min($selected, $count - 1))
        $offset = [int]$S.Offset
        if ($selected -lt $offset) { $offset = $selected }
        if ($selected -gt $offset + $visible - 1) { $offset = $selected - $visible + 1 }
        if ($offset -lt 0) { $offset = 0 }
    }
    else {
        $offset = 0
    }
    $S.Offset = $offset

    $reset = $script:Reset
    $bold = $script:Bold
    $dim = $script:Dim
    $eol = $script:ClrEol
    $lines = New-Object 'System.Collections.Generic.List[string]'

    # line 1: the counters and the file (last: its path may be long)
    $filter = Remove-ControlChar ([string]$S.Filter)
    $text = " chosts   Entries: $($view.Total)   On: $($view.On)   Off: $($view.Total - $view.On)"
    if ($filter.Length -gt 0) { $text += "   Filter: $filter" }
    $text += '   ' + (Remove-ControlChar ([string]$doc.Path))
    $lines.Add($dim + (Get-Head $text ($cols - 1)) + $reset + $eol)

    # line 2: outcome of the last action, or the add hint, or the pending changes
    $msg = Remove-ControlChar ([string]$S.Msg)
    if ($msg.Length -gt 0 -and ($Now - [datetime]$S.MsgTime).TotalSeconds -lt $script:MsgTtl) {
        $lines.Add($script:FgYellow + $bold + ' ' + (Get-Head $msg ($cols - 2)) + $reset + $eol)
    }
    elseif ($S.AddEdit) {
        $text = ' Type: ADDRESS name [name...] [# comment]      e.g.  127.0.0.1 app.test api.app.test'
        $lines.Add($dim + (Get-Head $text ($cols - 1)) + $reset + $eol)
    }
    elseif ($view.Pending -gt 0) {
        $text = " * $($view.Pending) pending change"
        if ($view.Pending -gt 1) { $text += 's' }
        $text += ' ' + $script:Sym.Dash + ' not written yet.  w: write   u: undo'
        $lines.Add($script:FgYellow + $bold + (Get-Head $text ($cols - 1)) + $reset + $eol)
    }
    else {
        $lines.Add($eol)
    }

    # column widths: state, address, names and, if there is room, comment.
    # A row is: marker(1) state(3) ' ' address ' ' names [' ' comment]
    $wip = [Math]::Min([int]$view.MaxIp, 39)
    $rest = [Math]::Max(10, $cols - 6 - $wip)
    $wn = $rest
    $wc = 0
    if ($view.HaveComment -and $rest - $view.MaxNames - 1 -ge 8) {
        $wn = $view.MaxNames
        $wc = $rest - $wn - 1
    }

    # column headers
    $hdr = ' ' + (Format-Cell 'ST' 3) + ' ' + (Format-Cell 'ADDRESS' $wip) + ' ' + (Format-Cell 'NAMES' $wn)
    if ($wc -gt 0) { $hdr += ' ' + (Format-Cell 'COMMENT' $wc) }
    $lines.Add($script:BgGreen + $script:FgBlack + $bold + (Format-Cell $hdr $cols) + $reset)

    # rows: group headers and entries
    for ($i = 0; $i -lt $visible; $i++) {
        $idx = $offset + $i
        if ($count -eq 0 -or $idx -ge $count) {
            if ($count -eq 0 -and $i -eq 0) {
                if ($filter.Length -gt 0) { $text = ' No entry matches the filter.' } else { $text = ' No entries found in this file.' }
                $lines.Add($dim + (Get-Head $text ($cols - 1)) + $reset + $eol)
            }
            else {
                $lines.Add($eol)
            }
            continue
        }
        $row = $rows[$idx]
        $isSel = ($idx -eq $selected)

        if ($row.Kind -eq 'g') {
            $title = [string]$doc.Titles[$row.Index]
            if ($title.Length -eq 0) { $title = '(untitled)' }
            $cell = Format-Cell (" $($script:Sym.Group) $title  ($($view.BlockOn[$row.Index])/$($view.BlockN[$row.Index]) on)") $cols
            if ($isSel) { $lines.Add($script:BgCyan + $script:FgBlack + $bold + $cell + $reset) }
            else { $lines.Add($bold + $cell + $reset) }
            continue
        }

        $l = $doc.Lines[$row.Index]
        $pend = $l.IsPending()
        if ($l.On) { $st = 'on' } else { $st = 'off' }
        # '*' = toggled, '+' = added in this session; both wait for w
        if ($l.Added) { $mark = '+' } elseif ($pend) { $mark = '*' } else { $mark = ' ' }
        $note = $l.Comment
        if ($l.Prot) {
            if ($note.Length -gt 0) { $note = 'system ' + $script:Sym.Dot + ' ' + $note } else { $note = 'system' }
        }

        if ($isSel) {
            $r = $mark + (Format-Cell $st 3) + ' ' + (Format-Cell $l.Ip $wip) + ' ' + (Format-Cell $l.Names $wn)
            if ($wc -gt 0) { $r += ' ' + (Format-Cell $note $wc) }
            $lines.Add($script:BgCyan + $script:FgBlack + (Format-Cell $r $cols) + $reset)
            continue
        }

        # An enabled entry is bright, a disabled one is dimmed; the marker and
        # the state of a pending change are yellow.
        if ($l.On) { $cSt = $script:FgGreen; $cIp = ''; $cNm = $bold + $script:FgWhite }
        else { $cSt = $script:FgRed; $cIp = $dim; $cNm = $dim }
        if ($pend) { $cSt = $bold + $script:FgYellow }
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append($script:FgYellow).Append($bold).Append($mark).Append($reset)
        [void]$sb.Append($cSt).Append((Format-Cell $st 3)).Append($reset).Append(' ')
        [void]$sb.Append($cIp).Append((Format-Cell $l.Ip $wip)).Append($reset).Append(' ')
        [void]$sb.Append($cNm).Append((Format-Cell $l.Names $wn)).Append($reset)
        if ($wc -gt 0) { [void]$sb.Append(' ').Append($dim).Append((Format-Cell $note $wc)).Append($reset) }
        [void]$sb.Append($eol)
        $lines.Add($sb.ToString())
    }

    $lines.Add((Format-Footer $S $cols) + $eol)

    if ($lines.Count -gt $Height) { $lines.RemoveRange([Math]::Max(0, $Height), $lines.Count - [Math]::Max(0, $Height)) }
    return $lines.ToArray()
}

# The escape sequences that put only the lines that differ from the previous
# frame on screen. Redrawing everything each time flickers.
function Get-FrameDiff([string[]]$Lines, [string[]]$Previous) {
    $sb = New-Object System.Text.StringBuilder
    $prev = @($Previous)
    for ($y = 0; $y -lt $Lines.Count; $y++) {
        if ($y -lt $prev.Count -and $Lines[$y] -ceq $prev[$y]) { continue }
        [void]$sb.Append($script:Esc).Append('[').Append($y + 1).Append(';1H').Append($Lines[$y])
    }
    if ($sb.Length -eq 0) { return '' }
    return $script:FrameBegin + $sb.ToString() + $script:FrameEnd
}

# The help screen, one string per line.
function Get-HelpLines([string]$Backup) {
    $b = $script:Bold
    $r = $script:Reset
    $d = $script:Dim
    $up = $script:Sym.KeyUp
    $down = $script:Sym.KeyDown
    return @(
        "$b $($script:Self) $($script:ChostsVersion) $($script:Sym.Dash) keys$r",
        '',
        "$b Navigation$r",
        "   $up $down  k j        previous / next row",
        '   PgUp PgDn       page                  g G  Home End   top / bottom of the list',
        '',
        "$b Entries$r",
        '   Space  Enter    enable / disable the entry (staged: marked with *)',
        '                   on a group row: enable / disable all its entries',
        '   a               add a new entry after the selected one (staged: marked with +)',
        '   d               remove an entry added in this session, before it is written',
        '   w               write the pending changes to the file',
        '   u               undo all the pending changes',
        '',
        "$b View$r",
        '   /               filter on names, addresses and comments (Enter applies, ESC clears)',
        '   r               reload the file from disk',
        '',
        '   ? h             this help                 q   quit',
        '',
        "$d Nothing is written until you press w. The previous file is kept as$r",
        "$d $(Remove-ControlChar $Backup)$r",
        "$d File to edit: CHOSTS_FILE variable (default %SystemRoot%\System32\drivers\etc\hosts).$r",
        '',
        "$d Press any key to go back...$r"
    )
}

# ---------------- WRITING ----------------

# The single write procedure. It is kept as text because the same text also runs
# in the elevated process (via -EncodedCommand), so it must not use anything
# defined in this file. It never throws: every outcome is an exit code.
#  0 written                        10 file missing, not a file, or a link
# 11 backup is a link or a folder   12 file or backup in use by another program
# 13 I/O error while replacing the content (only the backup holds the old one)
# 14 file is read-only              15 backup is read-only
# 16 cannot read the new content, or it is not the content chosts prepared
# 17 cannot read the file
# 18 cannot create the backup (the file is not touched yet)
# 20 access denied before the file was touched
# The file is opened before the backup is made: a denied or shared open
# leaves both the file and the old backup as they were, so 20 can be retried
# elevated. It is then overwritten in place on that same handle, which keeps
# its owner, ACL and attributes, like 'cp' does in the bash version.
$script:WriteProcedure = @'
param([string]$Hosts, [string]$Backup, [string]$Temp, [string]$Sha256)
$ErrorActionPreference = 'Stop'
$notFile = [IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Directory
$stage = 'check'
$fs = $null
try {
    $attr = [IO.File]::GetAttributes($Hosts)
    if ($attr -band $notFile) { return 10 }
    # Read-only stops administrators too: refused here, so no UAC is asked for it.
    if ($attr -band [IO.FileAttributes]::ReadOnly) { return 14 }
    $stage = 'temp'
    [byte[]]$new = [IO.File]::ReadAllBytes($Temp)
    # The path check does not cover the temp folder's path, so whoever could
    # rearrange it could hand over other content: only the exact bytes chosts
    # prepared are accepted, and those same bytes are written.
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hex = [BitConverter]::ToString($sha.ComputeHash($new)).Replace('-', '') }
    finally { $sha.Dispose() }
    if ($hex -ne $Sha256) { return 16 }

    $stage = 'open'
    $fs = [IO.FileStream]::new($Hosts, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::Read)
    # Checked again now that it is open. This reads the path again, so it only
    # narrows the race with a link swapped in after the first check; what stops
    # untrusted users from rearranging the path is the path check made before
    # elevation (Test-ElevationPath). Nothing is touched yet.
    if ([IO.File]::GetAttributes($Hosts) -band $notFile) { return 10 }

    $stage = 'read'
    # The old content is read through the open handle, so the backup holds
    # exactly the bytes about to be replaced (FileShare.Read keeps writers out).
    [byte[]]$old = New-Object byte[] $fs.Length
    $got = 0
    while ($got -lt $old.Length) {
        $n = $fs.Read($old, $got, $old.Length - $got)
        if ($n -le 0) { return 17 }
        $got += $n
    }

    $stage = 'backup'
    $battr = $null
    try { $battr = [IO.File]::GetAttributes($Backup) }
    catch {
        $b = $_.Exception.GetBaseException()
        if (-not ($b -is [IO.FileNotFoundException] -or $b -is [IO.DirectoryNotFoundException])) { throw }
    }
    if ($null -ne $battr) {
        if ($battr -band $notFile) { return 11 }
        if ($battr -band [IO.FileAttributes]::ReadOnly) { return 15 }
        [IO.File]::Delete($Backup)
    }
    # CreateNew refuses a file or folder already there, like set -C, but it
    # follows a dangling link planted between Delete and CreateNew: the path
    # check made before elevation (Test-ElevationPath) is what keeps untrusted
    # users out.
    $bs = [IO.FileStream]::new($Backup, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $bs.Write($old, 0, $old.Length)
        $bs.Flush($true)
    }
    finally { $bs.Dispose() }

    $stage = 'write'
    $fs.SetLength(0)
    $fs.Position = 0
    $fs.Write($new, 0, $new.Length)
    $fs.Flush($true)
    return 0
}
catch {
    $e = $_.Exception.GetBaseException()
    $denied = $e -is [UnauthorizedAccessException] -or $e -is [Security.SecurityException]
    $missing = $e -is [IO.FileNotFoundException] -or $e -is [IO.DirectoryNotFoundException] -or
        $e -is [IO.DriveNotFoundException] -or $e -is [ArgumentException] -or
        $e -is [NotSupportedException] -or $e -is [IO.PathTooLongException]
    # 0x80070020 sharing violation, 0x80070021 lock violation
    $shared = $e -is [IO.IOException] -and ($e.HResult -eq -2147024864 -or $e.HResult -eq -2147024863)
    # Only a failure in the 'write' stage can have changed the file.
    switch ($stage) {
        'check' { if ($denied) { return 20 }; return 10 }
        'temp' { return 16 }
        'open' {
            if ($denied) { return 20 }
            if ($shared) { return 12 }
            if ($missing) { return 10 }
            return 17
        }
        'read' { return 17 }
        'backup' {
            if ($denied) { return 20 }
            if ($shared) { return 12 }
            return 18
        }
    }
    return 13
}
finally {
    if ($null -ne $fs) { try { $fs.Dispose() } catch { } }
}
'@

function Invoke-WriteProcedure([string]$Hosts, [string]$Backup, [string]$Temp, [string]$Sha256) {
    return [int](& ([scriptblock]::Create($script:WriteProcedure)) $Hosts $Backup $Temp $Sha256)
}

# The SHA-256 of the bytes as uppercase hex, the form the write procedure computes.
function Get-Sha256Hex([byte[]]$Bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($Bytes)).Replace('-', '') }
    finally { $sha.Dispose() }
}

# The status line message for a failed write: the codes of the write procedure,
# 21 and 22 from Invoke-Elevated, 23 for an unexpected error (Write-HostsFile).
# $Backup is the backup path given to the procedure.
function Get-WriteMessage([int]$Code, [string]$Hosts, [string]$Backup) {
    $file = Remove-ControlChar $Hosts
    $bak = Remove-ControlChar (Get-FileName $Backup)
    switch ($Code) {
        10 { $why = "$file is missing, is not a regular file, or is a link." }
        11 { $why = "$bak is a link or a folder. Remove it and try again." }
        12 { $why = 'the file or its backup is in use by another program.' }
        13 { $why = "error while writing $file. If it is damaged, the previous version is in $bak." }
        14 { $why = 'the file is read-only: clear its read-only attribute and try again.' }
        15 { $why = "the backup $bak is read-only: clear its read-only attribute and try again." }
        16 { $why = 'cannot read the new content. Nothing was changed.' }
        17 { $why = "cannot read $file. Nothing was changed." }
        18 { $why = "cannot create the backup $bak. $file was not changed." }
        20 { $why = 'access was denied.' }
        21 { $why = 'administrator rights could not be requested.' }
        22 { $why = "the result of the write is unknown: check $file." }
        23 { $why = 'unexpected error.' }
        default { $why = "unknown error (code $Code)." }
    }
    return "write FAILED $($script:Sym.Dash) $why Your changes are still pending."
}

# Identities that may hold any right on the path: they can already change the
# system without chosts. Compared by SID, because names are localized.
function Get-TrustedSids() {
    return [string[]]@(
        'S-1-5-18',
        'S-1-5-32-544',
        'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464',
        [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    )
}

# Rights, as bits, that let another user rearrange the path the elevated process
# will follow. On the folder of the file, creating a file or a folder is enough:
# a link or a junction planted as the backup between its removal and its
# creation would redirect that write.
$script:ForbiddenRights = @{
    ancestor = 0xD0040  # Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership
    parent   = 0xD0046  # the same, CreateFiles, CreateDirectories
    file     = 0xD0116  # Write, Delete, ChangePermissions, TakeOwnership
}

# Why an element of the path is not safe for the elevated process, or ''.
function Get-AclProblem([object[]]$Rules, [string]$OwnerSid, [ValidateSet('ancestor', 'parent', 'file')][string]$Role, [string[]]$TrustedSids) {
    if ($TrustedSids -notcontains $OwnerSid) { return 'belongs to another user' }
    $forbidden = $script:ForbiddenRights[$Role]
    foreach ($r in $Rules) {
        if ($r.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) { continue }
        # An InheritOnly entry is a template for new children: it grants nothing here.
        if ($r.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) { continue }
        if ($TrustedSids -contains $r.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value) { continue }
        # Rights may come back as a raw mask: generic bits are mapped as the file
        # system does (GENERIC_ALL to FILE_ALL_ACCESS, GENERIC_WRITE to FILE_GENERIC_WRITE).
        $mask = [int]$r.FileSystemRights
        if ($mask -band 0x10000000) { $mask = $mask -bor 0x1F01FF }
        if ($mask -band 0x40000000) { $mask = $mask -bor 0x120116 }
        if ($mask -band $forbidden) { return 'can be changed by other users' }
    }
    return ''
}

# Decides whether the elevated process may write the file, like sudo_path_ok in
# the bash version: it writes wherever the path leads, so no other user may be
# able to rearrange it (CWE-59, CWE-367). Every element from the file up to the
# root of the volume must not be a link, must belong to a trusted identity and
# must not give others the rights in ForbiddenRights. This is also what closes
# the races left in the write procedure (a link swapped in after its checks).
# Returns '' or the reason, naming the element at fault.
function Test-ElevationPath([string]$Path, [string]$Backup) {
    $sidType = [Security.Principal.SecurityIdentifier]
    $trusted = Get-TrustedSids
    try {
        $file = [IO.Path]::GetFullPath($Path)
        $bak = [IO.Path]::GetFullPath($Backup)
    }
    catch { return "the path $Path is not valid" }
    # The trusted identities are local ones: on a share they mean nothing. Only
    # paths on a drive letter are accepted: the drive type below is known for those.
    $drive = [regex]::Match($file, '^(?:\\\\[?.]\\)?([A-Za-z]):\\')
    if (-not $drive.Success) {
        if ($file -match '^\\\\(?:[?.]\\UNC\\|[^?.\\])') { return 'the file is on a network share' }
        return 'the file is not on a drive letter (volume or device path)'
    }
    try { $network = ([IO.DriveInfo]::new($drive.Groups[1].Value).DriveType -eq [IO.DriveType]::Network) }
    catch { $network = $true }
    if ($network) { return 'the file is on a network share' }
    $folder = [IO.Path]::GetDirectoryName($file)
    # Only the folder of the file is checked for the backup.
    if (-not [string]::Equals([IO.Path]::GetDirectoryName($bak), $folder, [StringComparison]::OrdinalIgnoreCase)) {
        return "the backup $bak is not in the folder of the file"
    }
    try {
        if ([IO.File]::GetAttributes($bak) -band [IO.FileAttributes]::ReparsePoint) { return "the backup $bak is a link" }
    }
    catch {
        $b = $_.Exception.GetBaseException()
        if (-not ($b -is [IO.FileNotFoundException] -or $b -is [IO.DirectoryNotFoundException])) {
            return "the backup $bak cannot be checked"
        }
    }
    $item = $file
    $role = 'file'
    while ($item) {
        if ($role -eq 'file') { $what = "the file $item" } else { $what = "the folder $item" }
        try { $attr = [IO.File]::GetAttributes($item) }
        catch { return "$what cannot be checked" }
        if ($role -eq 'file' -and ($attr -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Directory))) {
            return "$what is a link or not a regular file"
        }
        if ($attr -band [IO.FileAttributes]::ReparsePoint) { return "$what is a link" }
        try {
            $acl = Get-Acl -LiteralPath $item -ErrorAction Stop
            $rules = @($acl.GetAccessRules($true, $true, $sidType))
            $owner = $acl.GetOwner($sidType)
            if ($null -eq $owner) { return "$what cannot be checked" }
            $why = Get-AclProblem $rules $owner.Value $role $trusted
        }
        catch { return "$what cannot be checked" }
        if ($why) { return "$what $why" }
        $item = [IO.Path]::GetDirectoryName($item)
        if ($role -eq 'file') { $role = 'parent' } else { $role = 'ancestor' }
    }
    return ''
}

# A single-quoted PowerShell literal: nothing inside it is expanded. The typographic
# single quotes count as quotes too, and are doubled as well.
function ConvertTo-PsLiteral([string]$Text) {
    return "'" + [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Text) + "'"
}

# The command for the elevated process: the same procedure text, with the paths
# as literals. Anything but an int from the procedure becomes exit code 1, so it
# can never pass for success.
function New-ElevatedCommand([string]$Hosts, [string]$Backup, [string]$Temp, [string]$Sha256) {
    $text = '$c = & {' + "`n" + $script:WriteProcedure + "`n} " +
        (ConvertTo-PsLiteral $Hosts) + ' ' + (ConvertTo-PsLiteral $Backup) + ' ' + (ConvertTo-PsLiteral $Temp) + ' ' +
        (ConvertTo-PsLiteral $Sha256) + "`nif (`$c -is [int]) { exit `$c }`nexit 1"
    return [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($text))
}

# The PowerShell executable of the edition in use, taken from its own folder
# rather than from the host process, which may be another program hosting it.
function Get-PowerShellExe() {
    if ($PSVersionTable.PSEdition -eq 'Core') { return Join-Path $PSHOME 'pwsh.exe' }
    return Join-Path $PSHOME 'powershell.exe'
}

# Runs the command in a new, hidden PowerShell process through the shell with
# $Verb ('runas' asks for administrator rights with the UAC prompt; the tests
# use 'open'), and returns its exit code; -1 if the prompt was cancelled, 21 if
# the process could not be started, 22 if its exit code cannot be read.
# Process.Start is used instead of Start-Process because Start-Process replaces
# the Win32 error with a localized message, and the cancelled prompt (1223)
# must be told apart.
function Invoke-Elevated([string]$EncodedCommand, [string]$Verb) {
    if (-not $Verb) { throw 'Invoke-Elevated: the verb is required' }
    $si = New-Object Diagnostics.ProcessStartInfo
    $si.FileName = Get-PowerShellExe
    $si.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' + $EncodedCommand
    $si.UseShellExecute = $true
    $si.Verb = $Verb
    $si.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
    try { $p = [Diagnostics.Process]::Start($si) }
    catch {
        $e = $_.Exception.GetBaseException()
        if ($e -is [ComponentModel.Win32Exception] -and $e.NativeErrorCode -eq 1223) { return -1 }
        return 21
    }
    if ($null -eq $p) { return 21 }
    try {
        $p.WaitForExit()
        $code = [int]$p.ExitCode
    }
    catch { return 22 }
    finally { $p.Dispose() }
    # A negative code is not one of the procedure (a crash): it must not read as -1.
    if ($code -lt 0) { return 22 }
    return $code
}

# The new content waits here for the elevated process. The folder does not
# inherit from the temp folder, which may grant rights to other users: only this
# user, SYSTEM and Administrators have access, set when it is created.
function New-PrivateFolder([string]$Path) {
    if (Test-Path -LiteralPath $Path) { throw "already exists: $Path" }
    $sec = New-Object Security.AccessControl.DirectorySecurity
    $sec.SetAccessRuleProtection($true, $false)
    foreach ($sid in @([Security.Principal.WindowsIdentity]::GetCurrent().User.Value, 'S-1-5-18', 'S-1-5-32-544')) {
        $id = New-Object Security.Principal.SecurityIdentifier $sid
        $sec.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule $id, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
    }
    # PowerShell 7 (.NET Core) has the create-with-ACL call only as an extension method.
    if ($PSVersionTable.PSVersion.Major -ge 6) { [IO.FileSystemAclExtensions]::Create([IO.DirectoryInfo]::new($Path), $sec) }
    else { [void][IO.Directory]::CreateDirectory($Path, $sec) }
}

# A full path, relative paths taken from the current PowerShell location. The
# elevated process starts in System32, so it must never get a relative one.
function Get-FullPath([string]$Path) {
    return [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path))
}

# Writes the pending changes (write_file in the bash version). The procedure is
# tried in this process first; only if it is denied before touching the file,
# and the path passes Test-ElevationPath, it runs again elevated through
# $Elevate (Invoke-Elevated, or a fake in the tests).
# Returns the message and, when the file was written, the document read back
# (empty if it cannot be read). Anything unforeseen becomes a plain failure
# message (code 23): no exception text reaches the screen, and the temp folder
# is removed all the same.
function Write-HostsFile([hashtable]$Doc, [string]$Backup, [scriptblock]$Elevate) {
    try { return Invoke-HostsWrite $Doc $Backup $Elevate }
    catch { return @{ Message = (Get-WriteMessage 23 $Doc.Path $Backup); Doc = $null } }
}

function Invoke-HostsWrite([hashtable]$Doc, [string]$Backup, [scriptblock]$Elevate) {
    # Counted here rather than with Get-View: the rows are not needed, and on a
    # large file building them takes a noticeable part of a second.
    $n = 0
    foreach ($l in $Doc.Lines) {
        # Same rule as HostsLine.IsPending(), inlined: a method call per line costs 27-64% on 5.1 for 20k-line files
        if ($l.Kind -eq 'e' -and ($l.Added -or $l.On -ne $l.Orig)) { $n++ }
    }
    if ($n -eq 0) { return @{ Message = 'nothing to write'; Doc = $null } }
    try {
        $hosts = Get-FullPath $Doc.Path
        $bak = Get-FullPath $Backup
    }
    catch { return @{ Message = (Get-WriteMessage 10 $Doc.Path $Backup); Doc = $null } }
    $disk = $null
    try { $disk = [IO.File]::ReadAllBytes($hosts) } catch { }
    if ($null -eq $disk -or -not (Test-SameBytes $disk $Doc.Loaded)) {
        return @{ Message = 'not written: the file changed on disk since it was loaded. Press r to reload (pending changes will be lost)'; Doc = $null }
    }

    [byte[]]$new = ConvertTo-HostsBytes $Doc
    $dir = Join-Path ([IO.Path]::GetTempPath()) ('chosts.' + [IO.Path]::GetRandomFileName())
    try {
        try {
            New-PrivateFolder $dir
            $temp = Join-Path $dir 'hosts.new'
            $fs = [IO.FileStream]::new($temp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try { $fs.Write($new, 0, $new.Length) }
            finally { $fs.Dispose() }
        }
        catch { return @{ Message = 'write FAILED: cannot prepare the new file'; Doc = $null } }

        $sha = Get-Sha256Hex $new
        $rc = Invoke-WriteProcedure $hosts $bak $temp $sha
        if ($rc -eq 20) {
            $why = Test-ElevationPath $hosts $bak
            if ($why) {
                return @{ Message = "write FAILED: administrator rights not requested $($script:Sym.Dash) $why"; Doc = $null }
            }
            $rc = [int](& $Elevate (New-ElevatedCommand $hosts $bak $temp $sha))
        }
        if ($rc -eq -1) { return @{ Message = 'write cancelled: administrator rights were not granted'; Doc = $null } }
        if ($rc -ne 0) { return @{ Message = (Get-WriteMessage $rc $Doc.Path $bak); Doc = $null } }
    }
    finally {
        try { if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop } } catch { }
    }

    # The changes are on disk now: the document is replaced even when the file
    # cannot be read back, so they are no longer shown as pending.
    $reload = Get-ReloadedDocument $hosts
    $reload.Doc.Path = $Doc.Path
    # The procedure reports what it did; the bytes read back confirm it.
    if (-not $reload.Read) { $msg = "written, but $($Doc.Path) cannot be read back" }
    elseif (Test-SameBytes $new $reload.Doc.Loaded) {
        $msg = "written $n change(s) $($script:Sym.Dash) previous version kept as $(Get-FileName $bak)"
    }
    else { $msg = "written, but the file on disk does not match: check $($Doc.Path)" }
    return @{ Message = $msg; Doc = $reload.Doc }
}

# ---------------- TERMINAL ----------------

# Saves what it changes, so Exit-Tui can put the console back as it was.
function Enter-Tui {
    $saved = @{ Done = $false; OutputEncoding = $null; InputEncoding = $null; TreatControlCAsInput = $null; CursorVisible = $null }
    try { $saved.OutputEncoding = [Console]::OutputEncoding } catch { }
    try { $saved.InputEncoding = [Console]::InputEncoding } catch { }
    try { $saved.TreatControlCAsInput = [Console]::TreatControlCAsInput } catch { }
    try { $saved.CursorVisible = [Console]::CursorVisible } catch { }
    try {
        # the symbols on screen and the accented letters typed in need UTF-8
        $utf8 = New-Object Text.UTF8Encoding $false
        [Console]::OutputEncoding = $utf8
        [Console]::InputEncoding = $utf8
        # Ctrl+C becomes a key, so the loop can exit cleanly with 130
        [Console]::TreatControlCAsInput = $true
        [Console]::Out.Write($script:Esc + '[?1049h' + $script:Esc + '[?25l')
    }
    catch {
        Exit-Tui $saved
        throw
    }
    return $saved
}

# Every step is tried on its own: one failed restore must not block the others.
function Exit-Tui([hashtable]$Saved) {
    if ($null -eq $Saved -or $Saved.Done) { return }
    $Saved.Done = $true
    try { [Console]::Out.Write($script:Esc + '[?7h' + $script:Esc + '[?2026l' + $script:Esc + '[?25h' + $script:Esc + '[?1049l') } catch { }
    if ($null -ne $Saved.OutputEncoding) { try { [Console]::OutputEncoding = $Saved.OutputEncoding } catch { } }
    if ($null -ne $Saved.InputEncoding) { try { [Console]::InputEncoding = $Saved.InputEncoding } catch { } }
    if ($null -ne $Saved.TreatControlCAsInput) { try { [Console]::TreatControlCAsInput = $Saved.TreatControlCAsInput } catch { } }
    if ($null -ne $Saved.CursorVisible) { try { [Console]::CursorVisible = $Saved.CursorVisible } catch { } }
}

function Test-InterruptKey([ConsoleKeyInfo]$Key) {
    if ($Key.KeyChar -eq [char]3) { return $true }
    # AltGr arrives as Ctrl+Alt: AltGr+C types a character on some layouts (Polish U+0107)
    $ctrl = [bool]($Key.Modifiers -band [ConsoleModifiers]::Control)
    $alt = [bool]($Key.Modifiers -band [ConsoleModifiers]::Alt)
    return ($Key.Key -eq [ConsoleKey]::C -and $ctrl -and -not $alt)
}

# Waits until a key is available or the time is over (the loop redraws meanwhile).
function Wait-KeyOrTimeout([int]$Milliseconds) {
    $tick = [Diagnostics.Stopwatch]::StartNew()
    while (-not [Console]::KeyAvailable -and $tick.ElapsedMilliseconds -lt $Milliseconds) { Start-Sleep -Milliseconds 10 }
}

# Only y / Y confirms; Ctrl+C quits like in bash (trap 'exit 130' INT).
# Returns 'yes', 'no' or 'interrupt'.
function Get-ConfirmationAnswer([ConsoleKeyInfo]$Key) {
    if (Test-InterruptKey $Key) { return 'interrupt' }
    if ($Key.KeyChar -ceq 'y' -or $Key.KeyChar -ceq 'Y') { return 'yes' }
    return 'no'
}

# The question on a red last line, like confirm in the bash version.
function Read-Confirmation([string]$Prompt) {
    $w = [Console]::WindowWidth
    $h = [Math]::Max(1, [Console]::WindowHeight)
    $text = Get-Head " $(Remove-ControlChar $Prompt) [y/N] " $w
    [Console]::Out.Write($script:Esc + "[$h;1H" + $script:BgRed + $script:FgWhite + $script:Bold + $text + $script:Reset + $script:ClrEol)
    return Get-ConfirmationAnswer ([Console]::ReadKey($true))
}

# Returns the key that closed the help.
function Show-Help([string]$Backup) {
    [Console]::Out.Write($script:Esc + '[2J' + $script:Esc + '[H' + ((Get-HelpLines $Backup) -join "`r`n") + "`r`n")
    return [Console]::ReadKey($true)
}

# ---------------- KEYS ----------------

# Rebuilds the rows after the document or the filter changed; the selection
# stays on its row when that row is still there.
function Update-View([hashtable]$S) {
    $S.View = Get-View $S.Doc $S.Filter
    $sel = Select-Row $S.View.Rows $S.CurKey $S.Selected
    $S.Selected = $sel.Selected
    $S.CurKey = $sel.CurKey
}

# Like bash move_to: clamped to the rows, and the selection key follows.
function Set-Selection([hashtable]$S, [int]$Index) {
    $rows = @($S.View.Rows)
    if ($Index -gt $rows.Count - 1) { $Index = $rows.Count - 1 }
    if ($Index -lt 0) { $Index = 0 }
    $S.Selected = $Index
    $S.CurKey = ''
    if ($rows.Count -gt 0) { $S.CurKey = "$($rows[$Index].Kind)$($rows[$Index].Index)" }
}

function Set-Message([hashtable]$S, [string]$Text) {
    $S.Msg = $Text
    $S.MsgTime = [datetime]::Now
}

# A character that can be typed into the filter or a new entry. A lone
# surrogate would leave half a character in the text.
function Test-TypedChar([char]$C) {
    return $C -ne [char]0 -and -not [char]::IsControl($C) -and -not [char]::IsSurrogate($C)
}

function Test-BackspaceKey([ConsoleKeyInfo]$Key) {
    return $Key.Key -eq [ConsoleKey]::Backspace -or $Key.KeyChar -eq [char]8 -or $Key.KeyChar -eq [char]127
}

# One key of the main loop. Returns '' to go on, 'quit', 'interrupt' (Ctrl-C,
# also during a confirmation: exit 130) or 'help'.
# $S.Confirm asks a question ({ param([string]$Prompt) } -> bool) and sets
# $S.Interrupted on Ctrl-C; $S.Elevate runs the elevated write (see Write-HostsFile).
function Invoke-KeyCommand([hashtable]$S, [ConsoleKeyInfo]$Key) {
    $result = Invoke-Key $S $Key
    if ($S.Interrupted) { return 'interrupt' }
    return $result
}

function Invoke-Key([hashtable]$S, [ConsoleKeyInfo]$Key) {
    if (Test-InterruptKey $Key) { return 'interrupt' }
    # Alt+key has no meaning here: bash gets it as ESC plus the key and ignores
    # it. AltGr arrives as Ctrl+Alt and types characters, so it goes through.
    $mods = $Key.Modifiers
    if (($mods -band [ConsoleModifiers]::Alt) -and -not ($mods -band [ConsoleModifiers]::Control)) { return '' }

    # Navigation and ESC work in every mode, like the escape sequences in bash.
    switch ($Key.Key) {
        ([ConsoleKey]::UpArrow) { Set-Selection $S ($S.Selected - 1); return '' }
        ([ConsoleKey]::DownArrow) { Set-Selection $S ($S.Selected + 1); return '' }
        ([ConsoleKey]::PageUp) { Set-Selection $S ($S.Selected - 10); return '' }
        ([ConsoleKey]::PageDown) { Set-Selection $S ($S.Selected + 10); return '' }
        ([ConsoleKey]::Home) { Set-Selection $S 0; return '' }
        ([ConsoleKey]::End) { Set-Selection $S (@($S.View.Rows).Count - 1); return '' }
        ([ConsoleKey]::Escape) {
            # cancels typing a new entry; otherwise cancels typing and clears the filter
            if ($S.AddEdit) {
                $S.AddEdit = $false
                $S.AddText = ''
                $S.Msg = ''
            }
            elseif ($S.FilterEdit -or $S.Filter) {
                $S.Filter = ''
                $S.FilterEdit = $false
                Update-View $S
            }
            return ''
        }
    }

    $c = $Key.KeyChar
    $enter = $Key.Key -eq [ConsoleKey]::Enter

    # Typing a new entry: Enter adds it if it is valid, otherwise the text stays
    # there to be corrected.
    if ($S.AddEdit) {
        if ($enter) { Add-TypedEntry $S }
        elseif (Test-BackspaceKey $Key) {
            if ($S.AddText.Length -gt 0) { $S.AddText = $S.AddText.Substring(0, $S.AddText.Length - 1) }
            $S.Msg = ''
        }
        elseif (Test-TypedChar $c) {
            if ($S.AddText.Length -lt 200) { $S.AddText += [string]$c }
            $S.Msg = ''
        }
        return ''
    }

    # Typing the filter: every key edits the text and the list is updated.
    if ($S.FilterEdit) {
        if ($enter) { $S.FilterEdit = $false }
        elseif (Test-BackspaceKey $Key) {
            if ($S.Filter.Length -gt 0) { $S.Filter = $S.Filter.Substring(0, $S.Filter.Length - 1) }
            Update-View $S
        }
        elseif (Test-TypedChar $c) {
            if ($S.Filter.Length -lt 40) { $S.Filter += [string]$c }
            Update-View $S
        }
        return ''
    }

    if ($enter -or $c -eq ' ') { Invoke-ToggleKey $S; return '' }
    $pending = $S.View.Pending
    switch -CaseSensitive ([string]$c) {
        'q' {
            if ($pending -eq 0) { return 'quit' }
            if (& $S.Confirm "Quit and lose $pending pending change(s)?") { return 'quit' }
            return ''
        }
        'j' { Set-Selection $S ($S.Selected + 1) }
        'k' { Set-Selection $S ($S.Selected - 1) }
        'g' { Set-Selection $S 0 }
        'G' { Set-Selection $S (@($S.View.Rows).Count - 1) }
        'a' {
            $S.AddEdit = $true
            $S.AddText = ''
            $S.Msg = ''
        }
        'd' { Remove-SelectedEntry $S }
        'w' { Invoke-WriteKey $S }
        'u' {
            if ($pending -eq 0) { Set-Message $S 'no pending changes' }
            elseif (& $S.Confirm "Undo $pending pending change(s)?") {
                Undo-Changes $S.Doc
                Update-View $S
                Set-Message $S 'pending changes undone'
            }
        }
        'r' { Invoke-ReloadKey $S }
        '/' { $S.FilterEdit = $true }
        '?' { return 'help' }
        'h' { return 'help' }
    }
    return ''
}

function Invoke-ToggleKey([hashtable]$S) {
    $rows = @($S.View.Rows)
    if ($rows.Count -eq 0) { return }
    # a new change shows the pending line at once
    $S.Msg = ''
    $msg = Invoke-Toggle $S.Doc $rows $S.Selected $S.Confirm
    if ($msg) { Set-Message $S $msg }
    Update-View $S
}

function Add-TypedEntry([hashtable]$S) {
    $entry = New-EntryLine $S.AddText
    if ($null -eq $entry.Line) {
        Set-Message $S $entry.Error
        return
    }
    $p = Add-Entry $S.Doc @($S.View.Rows) $S.Selected $entry.Line
    # the new entry must be visible
    $S.Filter = ''
    $S.CurKey = "e$p"
    Update-View $S
    $S.AddEdit = $false
    $S.AddText = ''
    Set-Message $S "added $($entry.Line.Names) $($script:Sym.Dash) not written yet, press w"
}

function Remove-SelectedEntry([hashtable]$S) {
    $rows = @($S.View.Rows)
    if ($rows.Count -eq 0) { return }
    $before = $S.Doc.Lines.Count
    $msg = Remove-AddedEntry $S.Doc $rows $S.Selected
    if ($S.Doc.Lines.Count -ne $before) {
        $S.CurKey = ''
        Update-View $S
    }
    Set-Message $S $msg
}

function Invoke-WriteKey([hashtable]$S) {
    $r = Write-HostsFile $S.Doc $S.Backup $S.Elevate
    if ($null -ne $r.Doc) {
        $S.Doc = $r.Doc
        Update-View $S
    }
    Set-Message $S $r.Message
    # a UAC prompt may have covered the screen: every line is rewritten
    $S.Prev = @()
}

function Invoke-ReloadKey([hashtable]$S) {
    $pending = $S.View.Pending
    if ($pending -gt 0 -and -not (& $S.Confirm "Reload from disk and lose $pending pending change(s)?")) { return }
    $reload = Get-ReloadedDocument $S.Doc.Path
    $S.Doc = $reload.Doc
    Update-View $S
    if ($reload.Read) { Set-Message $S 'reloaded from disk' }
    else { Set-Message $S 'reload FAILED: the file cannot be read' }
}

# ---------------- START ----------------

# The file to edit: CHOSTS_FILE, or the system hosts file. A relative path is
# taken from the PowerShell location, which can differ from the process folder.
# '' when neither is known: Get-StartupError then says so.
function Resolve-HostsPath([string]$EnvValue, [string]$SystemRoot) {
    if (-not $EnvValue) {
        if (-not $SystemRoot) { return '' }
        return Join-Path $SystemRoot 'System32\drivers\etc\hosts'
    }
    try { return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($EnvValue) }
    catch { return $EnvValue }
}

# What stops chosts before the interface starts, checked in the order of the
# bash version: Code is the exit code; Text is '' when it can start.
function Get-StartupError([string[]]$Arguments, [string]$Path, [bool]$Interactive) {
    $first = ''
    if ($Arguments.Count -gt 0) { $first = [string]$Arguments[0] }
    if ($first -ceq '--version') { return @{ Code = 0; Text = "$($script:Self) $($script:ChostsVersion)" } }
    if ($first -ceq '-h' -or $first -ceq '--help') {
        $usage = @(
            "Usage: $($script:Self) [--help | --version]", '',
            'Interactive switchboard for the hosts file: Space toggles an entry,',
            'w writes the pending changes, ? shows all the keys.', '',
            'Environment:',
            '  CHOSTS_FILE   file to edit (default: %SystemRoot%\System32\drivers\etc\hosts)'
        )
        return @{ Code = 0; Text = ($usage -join [Environment]::NewLine) }
    }
    if ($first) { return @{ Code = 2; Text = "Error: unknown argument '$(Remove-ControlChar $first)' (try --help)." } }
    if (-not $Interactive) { return @{ Code = 1; Text = 'Error: an interactive terminal is required.' } }
    if (-not $Path) {
        return @{ Code = 1; Text = 'Error: the hosts file cannot be found: SystemRoot is not set. Set CHOSTS_FILE to its path.' }
    }
    $shown = Remove-ControlChar $Path
    if (-not [IO.File]::Exists($Path)) { return @{ Code = 1; Text = "Error: '$shown' not found." } }
    try { [IO.File]::OpenRead($Path).Dispose() }
    catch { return @{ Code = 1; Text = "Error: '$shown' is not readable." } }
    return @{ Code = 0; Text = '' }
}

# ---------------- MAIN LOOP ----------------

function Start-Chosts([string[]]$Arguments) {
    $path = Resolve-HostsPath ([string]$env:CHOSTS_FILE) ([string]$env:SystemRoot)
    $interactive = -not ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected)
    $startup = Get-StartupError $Arguments $path $interactive
    if ($startup.Text) {
        if ($startup.Code -eq 0) { [Console]::Out.WriteLine($startup.Text) }
        else { [Console]::Error.WriteLine($startup.Text) }
        return $startup.Code
    }
    $doc = Read-HostsDocument $path
    if ($null -eq $doc) {
        [Console]::Error.WriteLine("Error: cannot read '$(Remove-ControlChar $path)'.")
        return 1
    }

    # fail fast: a non-terminating error must not leave the loop half-working
    $ErrorActionPreference = 'Stop'
    $S = @{
        Doc = $doc; View = $null; Selected = 0; Offset = 0; CurKey = ''; Filter = ''; FilterEdit = $false
        AddText = ''; AddEdit = $false; Msg = ''; MsgTime = [datetime]::MinValue; Prev = @()
        Backup = (Get-BackupPath $path); Interrupted = $false
        Elevate = { param([string]$Cmd) Invoke-Elevated $Cmd 'runas' }
    }
    # $S is found through dynamic scope: this block only runs from Invoke-KeyCommand,
    # called by the loop below, so Start-Chosts' $S is always on the call stack.
    # GetNewClosure would hide the script's functions (Read-Confirmation), and
    # passing $S as an argument would change the signature of Invoke-Toggle.
    $S.Confirm = {
        param([string]$Prompt)
        $answer = Read-Confirmation $Prompt
        if ($answer -eq 'interrupt') { $S.Interrupted = $true }
        # the question used the last line
        $S.Prev = @()
        return $answer -eq 'yes'
    }
    Update-View $S
    # Start on the first entry rather than on its group header.
    if (@($S.View.Rows).Count -gt 1) { Set-Selection $S 1 }

    $code = 0
    $failure = $null
    $saved = $null
    try {
        $saved = Enter-Tui
        $lastW = -1
        $lastH = -1
        $redraw = $true
        :main while ($true) {
            $now = [datetime]::Now
            $w = [Console]::WindowWidth
            $h = [Math]::Max(1, [Console]::WindowHeight)
            if ($w -ne $lastW -or $h -ne $lastH) {
                # after a resize everything is rewritten
                $S.Prev = @()
                $lastW = $w
                $lastH = $h
                $redraw = $true
            }
            # once more when the message on the second line expires
            if ($S.Msg -and ($now - [datetime]$S.MsgTime).TotalSeconds -ge $script:MsgTtl) {
                $S.Msg = ''
                $redraw = $true
            }
            if ($redraw) {
                $lines = @(New-Frame $S $w $h $now)
                $out = Get-FrameDiff $lines $S.Prev
                if ($out) { [Console]::Out.Write($out) }
                $S.Prev = $lines
                $redraw = $false
            }

            # up to 100 ms for a key, then every queued key before the next draw (keys held down)
            Wait-KeyOrTimeout 100
            while ([Console]::KeyAvailable) {
                $cmd = Invoke-KeyCommand $S ([Console]::ReadKey($true))
                $redraw = $true
                switch ($cmd) {
                    'quit' { $code = 0; break main }
                    'interrupt' { $code = 130; break main }
                    'help' {
                        $k = Show-Help $S.Backup
                        if (Test-InterruptKey $k) { $code = 130; break main }
                        # the help used the whole screen
                        $S.Prev = @()
                    }
                }
            }
        }
    }
    catch { $failure = $_ }
    finally { Exit-Tui $saved }
    if ($null -ne $failure) {
        # written after the restore, so it lands on the normal screen
        [Console]::Error.WriteLine('Error: ' + (Remove-ControlChar $failure.Exception.Message))
        return 1
    }
    return $code
}

if ($MyInvocation.InvocationName -ne '.') { exit (Start-Chosts $args) }
