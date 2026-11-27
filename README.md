# chosts

An interactive switchboard for the system hosts file: enable and disable its
entries, and add new ones, from the terminal, htop style. It is a single bash script, runs on
Linux and macOS, and works with the stock macOS bash (3.2) with no extra
packages.

![chosts listing the entries of the hosts file, grouped, with one entry disabled and one added, both pending](docs/screenshot.png)

## Why

Switching a hostname between your machine, a staging server and production
usually means opening `/etc/hosts` in an editor with `sudo`, commenting one
line, uncommenting another and hoping not to break anything. chosts turns that
into: move to the entry, press `Space`, press `w`.

- **A single bash file, nothing to install.** Copy it and run it. All it needs
  is bash 3.2 and the tools already on the system.
- **It only comments and uncomments.** Disabling an entry puts a `#` in front
  of the line; enabling it removes it. You can also add a new entry. Every
  other line of the file is written back byte for byte, and nothing is ever
  deleted.
- **Nothing is written by accident.** Changes are staged and reach the disk
  only when you press `w`. The previous version of the file is kept as a backup.
- **No root shell.** chosts runs as your user and calls `sudo` only for the
  single copy that replaces the file.

## Requirements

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
```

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

## Notes

- **Name resolution cache.** Most systems pick up a changed hosts file
  immediately. If a name still resolves to the old address on macOS, flush the
  cache with `sudo dscacheutil -flushcache; sudo killall -HUP mDNSResponder`.
- **Large files.** The script is plain bash: files with tens of thousands of
  lines, such as ad-blocking lists, take a long time to load.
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
