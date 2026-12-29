# SmartHighlightNPP (macOS)

SmartHighlight plugin for Nextpad++ (macOS):

- Dockable highlight panel with 10 editable colors, saved between sessions, following light/dark mode
- Quick highlight colors in the editor's right-click menu
- Highlight presets (four built-in sets and your own) and `.cch` import/export
- Optional per-folder highlight lists
- Cisco log parsing: Q.850 cause codes, DTMF blocks, X.509 and SAML decoding, with hover tips
- Nested archive extractor (the original archive goes to the Trash by default)
- Phone Control (prototype): view a Cisco IP phone's screen and send keys
- Toolbar buttons: toggle panel, Phone Control, Extract Archive

## Credits

Written by **Anthony Nunez** ([@tonynupe](https://github.com/tonynupe)) — original:
[tonynupe/SmartHighlightNPP](https://github.com/tonynupe/SmartHighlightNPP). It is a
port of his Sublime Text package [tonynupe/CiscoCollab](https://github.com/tonynupe/CiscoCollab).

Reviewed, fixed and packaged for the Nextpad++ plugin catalog by **Andrey Letov**
([@aletik](https://github.com/aletik)): the host message IDs, the data-loss, decompression-bomb
and pipe-deadlock fixes, the build script and tests, and releases 1.0.5 to 1.0.8. His history is
kept in the [staging repository](https://github.com/nextpad-plus-plus-plugins/SmartHighlightNPP.macos).

This repository is built from source that can be reviewed and reproduced, and the history shows
what changed and why. It was forked at tag `1.0.4` (commit `3446331`).

## Menu and settings

Plugins > SmartHighlight:

| Command | Shortcut |
|---|---|
| Toggle SmartHighlight Panel | Cmd+Ctrl+H |
| Phone Control (prototype)... | |
| Extract Archive... | |
| Clear Cisco Overlay | Cmd+Ctrl+C |
| Install/Update Cisco Language (UDL) | |

Highlighting, next/previous, presets, parsing and XML/SAML formatting are in the panel. Highlighting,
parsing, XML formatting and extraction are also in the editor's right-click "SmartHighlight" submenu.

Settings (gear in the panel):

- Auto color, **Solid highlight (inverted text)** (on by default: opaque background with white or
  dark text, chosen for contrast; off = translucent box), debug-log wrapping, hover tips, and a hint
  when a file looks like a Cisco log.
- **Highlight scope:** off = one global list. On = a list per folder, or the list of the nearest
  parent folder that already has one. "Use parent folder's list" merges a folder into its parent.
- **After extracting, the original archive:** moved to the Trash (default), deleted, or kept.
  Archives found inside the extracted folder (nested archives and loose `.gz` files) are removed
  for good once they have been unpacked.
- **Show diagnostic messages** in the log (off by default).

Presets: panel > list-star button (SIP/CUCM, Errors, Media/DTMF, SAML/SSO, and your own saved sets).
Files over 2 MB are highlighted around the visible window and refreshed as you scroll; next/previous
highlight only sees that window on those files.

DTMF names follow the CiscoCollab table: config `BestEffort / PreferOOB / Prefer2833 / PreferBoth`,
method `NoDTMF / OOB / RFC2833 / OOB + RFC2833 / UnknownDTMF`.

## Phone Control (prototype)

Opens a floating panel that shows a Cisco IP phone's screen and sends keys through the phone's
`/CGI/Screenshot` and `/CGI/Execute` APIs. It is based on the idea of
[avholloway/cisco-phone-controller](https://github.com/avholloway/cisco-phone-controller) (GPL-3);
no code was copied.

- Needs the phone's web access enabled, a route to the phone, and a CUCM end or application user
  that has the phone under Controlled Devices.
- The phone checks the login against its Authentication URL, so that URL must be reachable from the
  phone. Use an IP address, not a short hostname.
- Keys, dial pad, Make Call, Run Macro, Join/Stop Audio, Display Text, and clicks on the screen for
  softkeys and line keys. A "Last command" line shows whether the phone accepted or refused each one.
- Tested on a CP-8811 only. That model refuses `Key:Settings`; use `Applications`.
- A screenshot is an uncompressed bitmap, so the screen refreshes about every 8 seconds.
- The password is stored in the macOS Keychain only if "Remember in Keychain" is ticked. For HTTPS, the
  phone's certificate is accepted for the host you typed, since phones use self-signed certificates.

## Naming

The folder name and the dylib name are **not** independent. `NppPluginManager.mm`
derives the dylib name from the directory name and skips the plugin silently if
they disagree, so this ships as:

```
SmartHighlightNPP/
└── SmartHighlightNPP.dylib
```

Upstream shipped `CiscoCollab/CiscoCollab.dylib` while its catalog entry declared
`folder-name: SmartHighlight`, which is why it could not install. There is only
one dylib — it exports the five plugin entry points and is the whole plugin. It
is not a library, and nothing else links against it; `CiscoCollab.dylib` was just
what the author's hand-run build happened to emit.

The plugin calls itself **SmartHighlight** in the Plugins menu and panel title
(`getName()`), which is the human-facing name; `folder-name` is the package slug.
The Cisco features — Q.850 / DTMF / X.509 parsing on the cursor line, and the
CiscoCollab UDL — are a specialist layer on a general-purpose highlighter, so the
catalog `display-name` is the right place to carry that context.

## Build

```sh
./build.sh              # build + verify + package
./build.sh --no-zip     # build + verify only
```

Universal (arm64 + x86_64), deployment target 10.13, built with ARC (`-fobjc-arc`), and no
dependencies beyond the system frameworks (Cocoa, CoreFoundation, Security). `build.sh` fails the
build unless the output is universal, exports exactly the five entry points, has no non-system
dependencies, carries a real `current_version`, and zips as `<folder>/<folder>.dylib`.

## Test

```sh
./test/run.sh           # 43 assertions, ~5s
```

The harness includes the translation unit directly (the helpers are `static`) and
is compiled with a 1 MB decompression ceiling and a depth limit of 3 so the guards
can be exercised cheaply. The shipped build uses 2 GB / 50.

## Changes from upstream 1.0.4

| Fix | Why |
|---|---|
| Archives go to the **Trash**, not `removeItemAtPath:` | The archive the user picked was unlinked outright after extraction — unrecoverable, with nothing in the open panel warning them. It may be their only copy. |
| **gzip output streamed to disk, capped at 2 GB** | `gzip -dc` was read fully into one `NSData`. Measured ~1029:1 expansion (203 KB → 200 MB), and the plugin shares the editor's address space, so a hostile `.gz` OOM'd the editor and took unsaved tabs with it. |
| **Nested recursion bounded to 50** | The walk had no depth limit at all; an archive containing itself recursed until the disk filled. 50 matches the Python tool this was ported from. |
| **`ccRunTask` / `ccRunTaskCapture` drain their pipes** | `standardOutput` was an undrained `NSPipe`: any tool emitting more than the 64 KB pipe buffer (7z prints a line per entry) blocked forever and `waitUntilExit` never returned. |
| **Config falls back to Application Support** | The fallback named `~/.notepad++/plugins/Config`, a pre-rebrand path the host abandoned; writing there silently re-created a dead directory. |
| **`current_version` stamped** | Was `0.0.0`, so Plugins Admin could not report the installed version. |
| Build script + test harness added | Upstream had neither, so the released binary could not be reproduced from — or checked against — its source. |

Behaviour, UI, parsing and highlighting changed in 1.0.10; see
[RELEASE_NOTES_v1.0.10.md](RELEASE_NOTES_v1.0.10.md). Settings written by earlier builds to
`~/.notepad++/plugins/Config` are copied to the host's config folder on first start, without
overwriting existing files.

## Security review

See [SECURITY.md](SECURITY.md) for the full list of what the plugin connects to, runs, reads and
writes. In short: the highlighter, parsers and extractor have no network capability. Phone Control is
the one exception: it connects only to the phone address you enter, with the credentials you provide
(Basic authentication). A password is stored only in the macOS Keychain, and only if you tick
"Remember in Keychain".

Subprocesses use argv arrays and absolute paths, with no shell invocation, and there is no dynamic
code loading or obfuscation. Path traversal in extraction is contained — `tar` refuses `..` and
symlink members, `ditto` normalises them into the destination, and `NSDirectoryEnumerator` does
not follow directory symlinks.

## Note: the CiscoCollab UDL could live in the UDL index instead

"Install/Update Cisco Language (UDL)" writes an embedded `CiscoCollab.xml` straight
into `userDefineLangs/`, bypassing UDL Admin and the [nppUDLList](https://github.com/nextpad-plus-plus/nppUDLList)
index entirely. It is a candidate to be pulled into that index instead.

The index already contains a **mechanically converted** copy of the same language:
`UDLs-Sublime/Cisco.xml`, produced by `tools/sublime2udl.py` from the author's
Sublime package. Both have the same 28 keyword groups and the same extension list
(`cfg txt gzo log`), so they share a lineage — but that converted copy is **not
listed in `udl-list.json`**, and it is the weaker of the two:

```
Comments   plugin  : 00! 01 02 03 04
           Cisco.xml: 00  01 02 03 04
```

The plugin's hand-tuned version declares `!` as the line-comment character — the
comment marker in Cisco IOS configs — which the conversion dropped, along with the
number prefixes (`+-[({<`). 13 of 28 groups are identical; the other 15 differ, and
in every case the plugin's is the more complete.

So the plugin's UDL is worth publishing into `udl-list.json` in its own right (it
would improve the existing `Cisco.xml`). If it is, this plugin could drop the UDL
writer and its menu item, and let UDL Admin own installation, updates, dark-mode
handling and Global Override. That is the author's call — the UDL is his work.

Note: the host's built-in Normal Text language claims `.txt` (and Properties claims `.cfg`), so the
CiscoCollab UDL does not apply to those files unless the host's `langs.xml` is edited. `.log` and
`.gzo` are unaffected.

## Requirements

Nextpad++ **1.0.8 or newer**. "Install/Update Cisco Language (UDL)" writes to the host's
`userDefineLangs` folder, resolved through the host (it follows the "Settings on cloud" setting).

## License

Licensed under the **GNU General Public License v2.0 or later**. See
the [LICENSE](LICENSE) file.