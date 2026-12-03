# chosts

An interactive switchboard for the system hosts file: enable and disable its
entries, and add new ones, from the terminal, htop style. It is a single
script: bash for Linux and macOS, PowerShell for Windows. The bash version works
with the stock macOS bash (3.2) with no extra packages.

![chosts listing the entries of the hosts file, grouped, with one entry disabled and one added, both pending](docs/screenshot.png)

## Why

Switching a hostname between your machine, a staging server and production
usually means opening `/etc/hosts` (on Windows, the hosts file in
`System32\drivers\etc`) in an editor with administrator rights, commenting one
line, uncommenting another and hoping not to break anything. chosts turns that
into: move to the entry, press `Space`, press `w`.

- **A single file, nothing to install.** Copy it and run it. The bash version
  needs only bash 3.2 and the tools already on the system; the PowerShell
  version needs only PowerShell.
- **It only comments and uncomments.** Disabling an entry puts a `#` in front
  of the line; enabling it removes it. You can also add a new entry. Every
  other line of the file is written back byte for byte, and nothing is ever
  deleted.
- **Nothing is written by accident.** Changes are staged and reach the disk
  only when you press `w`. The previous version of the file is kept as a backup.
- **No root shell.** chosts runs as your user. On Linux and macOS it calls
  `sudo` only for the single copy that replaces the file; on Windows it asks
  for administrator rights only for that write.

## Requirements

On Linux and macOS (for Windows, see [Windows (PowerShell)](#windows-powershell)):

- bash 3.2 or later
- `tput` (ncurses), `cp`, `mktemp`
- `sudo`, when the hosts file is not writable by your user (the usual case)

## Installation

Copy the `chosts` file somewhere on your `PATH`:

```sh
sudo install -m 755 chosts /usr/local/bin/chosts
```

## Usage

```sh
chosts                                 # edits /etc/hosts
CHOSTS_FILE=/path/to/hosts chosts      # edits another file
chosts --version                       # print the version and exit
```

The version is also shown at the top of the help screen (`?`).

### Keys

| Key | Action |
|---|---|
| `↑` `↓` / `k` `j` | Previous / next row |
| `PgUp` `PgDn` | Page up / down |
| `g` `G` / `Home` `End` | Top / bottom of the list |
| `Space` / `Enter` | Enable / disable the entry; on a group row, the whole group |
| `a` | Add a new entry after the selected one |
| `d` | Remove an entry added in this session and not written yet |
| `w` | Write the pending changes to the file |
| `u` | Undo all the pending changes |
| `/` | Filter by name, address or comment (`Enter` applies, `ESC` clears) |
| `r` | Reload the file from disk |
| `?` `h` | Help |
| `q` | Quit |

### How changes are applied

Toggling an entry only marks it as pending: it is shown with a `*` and the
second line of the screen counts the pending changes. Nothing reaches the disk
until you press `w`. Quitting, reloading or undoing with pending changes asks
for confirmation.

When you press `w`, chosts:

1. checks that the file on disk is still the one it loaded; if another program
   changed it in the meantime, nothing is written and you are asked to reload;
2. saves the current file as `<file>.chosts.bak` (for example
   `/etc/hosts.chosts.bak`), replacing the previous backup;
3. overwrites the file in place, keeping its owner and permissions.

If your user cannot write the file, steps 2 and 3 are run through `sudo`, which
may ask for your password. chosts never sees or stores it.

For safety, `sudo` is used only when nobody else could redirect the write: the
file must be a regular file, not a symbolic link, and its folder and every
folder above it must belong to root or to you, not be writable by group or
others and have no access control list. The backup is never written through a
symbolic link. A normal
`/etc/hosts` meets all of this; a hosts file kept in a shared folder does not,
and chosts refuses to write it with `sudo`.

### Adding an entry

Press `a` and type the entry as you would write it in the file:

```
127.0.0.1 app.test api.app.test   # optional comment
```

`Enter` adds it right after the selected entry, so it joins the same group; on
a group row it goes at the end of that group. The address must be a valid IPv4
or IPv6 address and each name may contain letters, digits, `.`, `-` and `_`;
anything else is refused and the text stays there to be corrected.

A new entry is staged like a toggle: it is marked with `+` and is written only
when you press `w`. Until then `d` removes it and `u` discards it together with
the other pending changes. Entries that are already in the file cannot be
removed from chosts: disable them instead.

### What counts as an entry

- `ADDRESS name [name...]` is an enabled entry. The address can be IPv4 or
  IPv6, and a trailing `# comment` is shown in the COMMENT column.
- The same line with a `#` in front is a disabled entry.
- Any other line (comments, blank lines, anything that does not parse) is left
  alone and never shown as an entry.

A commented line that happens to look like an entry, for example
`# 10.0.0.1 is the gateway`, is listed as a disabled entry. Nothing happens to
it unless you enable it.

### Groups

Consecutive entries form a group. Its title is the first comment in the block
of comment lines right above it:

```
# Shop, local stack
127.0.0.1   shop.test api.shop.test   # web and api
#127.0.0.1  db.shop.test
127.0.0.1   mail.shop.test
```

On a group row, `Space` disables all the entries of the group if any of them is
enabled, otherwise it enables them all. A blank line or a comment ends a group.
With a filter active, a group toggle acts only on the entries shown.

### System entries

Entries for `localhost`, `broadcasthost` and the usual IPv6 names
(`ip6-localhost`, `ip6-allnodes`, ...) are marked as `system`. Disabling one
asks for confirmation, and group toggles skip them.

## Windows (PowerShell)

`chosts.ps1` is the same tool as a single PowerShell file, with nothing to
install.

Requirements:

- Windows 11 with Windows Terminal (other terminals and Windows 10 are not
  supported)
- Windows PowerShell 5.1 or PowerShell 7

Run it from the folder that contains the file. The execution policy differs
from machine to machine, and a downloaded file is usually refused by the default
one, so there are two ways to start it.

**One-off, without changing any setting:**

```powershell
powershell -ExecutionPolicy Bypass -File .\chosts.ps1    # Windows PowerShell 5.1
pwsh -ExecutionPolicy Bypass -File .\chosts.ps1          # PowerShell 7
```

`-ExecutionPolicy Bypass` applies only to that run; nothing is saved.

**As `.\chosts.ps1` from an open PowerShell window**, after doing this once:

```powershell
Unblock-File .\chosts.ps1
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
```

`Unblock-File` removes the "downloaded from the internet" mark that Windows puts
on the file, and `Set-ExecutionPolicy ... RemoteSigned` allows your own and
unblocked scripts to run.

`Set-ExecutionPolicy` is a **permanent** change for your user account. If a
Group Policy sets the policy (`Get-ExecutionPolicy -List` shows `MachinePolicy`
or `UserPolicy`), `-ExecutionPolicy Bypass` has no effect and the script must
be allowed by whoever manages the policy.

The keys, the groups, the system entries, the way entries are added and
`--version` are the same as described above. The differences from the bash
version:

- **File.** By default it edits `%SystemRoot%\System32\drivers\etc\hosts`. To
  edit another file, for example a copy to try the tool on, set the variable
  first: `$env:CHOSTS_FILE = 'C:\temp\hosts'`.
- **Administrator rights.** chosts runs as your user and tries to write the
  file directly. Only if Windows denies that, it asks for administrator rights
  (the UAC prompt) for the write alone, in a short PowerShell process that
  receives the new content. That process checks again that the file is not a
  link and that the new content is exactly the one chosts prepared (SHA-256),
  then writes it. If you cancel the prompt, nothing is written and the changes
  stay pending.
- **Path check before the UAC prompt.** Before asking for administrator
  rights, chosts checks the path, as the bash version does for `sudo`. The file
  and every folder above it up to the root of the drive must not be links, and
  each must belong to `SYSTEM`, `Administrators`, `TrustedInstaller` or you.
  No one else may be able to delete those folders or what they contain, change
  their permissions or take ownership of them, or create files or folders in
  the folder of the file. For the file itself, no one else may be able to write
  it or its attributes, delete it, change its permissions or take ownership of
  it. The backup must not be a link either. A file on a network share, or on a
  path without a drive letter, is refused. If the check fails, chosts says why
  and does not ask. A normal `C:\Windows\System32\drivers\etc\hosts` meets all
  of this.
- **Read-only file.** If the hosts file is read-only, chosts refuses with a
  clear message and does not ask for administrator rights. If it is the backup
  that is read-only and your user cannot write the file, the prompt appears
  first, then the write is refused and the file stays unchanged. chosts never
  changes file attributes: clear the read-only attribute yourself and write
  again.
- **Byte for byte.** The lines you do not touch are written back exactly as
  they were: the byte order mark (BOM) if there is one, and the ending of each
  line (CRLF, LF or a mix). Added lines are UTF-8. Added lines, and a missing
  final newline, follow the first line of the file: CRLF if it ends with CRLF,
  otherwise LF; an empty file gets CRLF.
- **Temporary copy.** The new content waits in a private folder under your temp
  folder, readable only by you, `SYSTEM` and `Administrators`. It is removed
  after the write, whether it worked or not.
- **Backup.** As in bash: `<file>.chosts.bak` next to the file, for example
  `hosts.chosts.bak`.

## Notes

- **Name resolution cache.** Most systems pick up a changed hosts file
  immediately. If a name still resolves to the old address on macOS, flush the
  cache with `sudo dscacheutil -flushcache; sudo killall -HUP mDNSResponder`.
  On Windows, if a name still resolves to the old address, run
  `ipconfig /flushdns`.
- **Microsoft Defender.** Microsoft Defender can detect suspicious changes to
  the hosts file as `SettingsModifier:Win32/HostsFileHijack`. When it remediates
  the threat it resets the hosts file to default, removing any existing entries.
  Microsoft states that the hosts file is not a supported method of managing
  network connections to Windows devices. chosts keeps the previous version as
  `<file>.chosts.bak`.
- **Large files.** The bash script is plain bash: files with tens of thousands
  of lines, such as ad-blocking lists, take a long time to load. The PowerShell
  version is also slow on very large files.
- **Formatting of changed lines.** A line you toggle is written as its content
  with or without a leading `# `; indentation in front of it is not kept. Lines
  you do not toggle are never reformatted.
- **Final newline.** The file is always written with a newline at the end,
  even if it did not have one.
- **bash 3.2.** Idle refreshes happen once per second instead of ten times per
  second, and the filter accepts ASCII characters only. Key response is
  immediate in both cases.

## Disclaimer

chosts is provided "as is", without warranty of any kind. It edits a system
file that affects how names are resolved on your machine, so use it at your own
risk: the author accepts no responsibility for any damage, loss of
connectivity or other problem caused by its use. See the [license](LICENSE)
for the full terms.

## Credits

Written by Giuseppe Pace, with the assistance of
[Claude](https://claude.com/claude-code) (Anthropic).

## License

[MIT](LICENSE)
