# Security notes: SmartHighlightNPP (macOS)

This describes what the plugin does with the network, with other programs and with files. It was
written from a read of `SmartHighlight.mm`; every item below points at a function you can check.

## Network

The only network code is the **Phone Control** panel (`CCPhoneController`). It is opened from the
Plugins menu or the toolbar and does nothing until the user presses Connect.

- **Where it connects:** only to the phone address the user types, over HTTP, or HTTPS if the box is
  ticked, on the default port. It requests `/CGI/Screenshot` (GET) and `/CGI/Execute` (POST).
- **What it sends:** HTTP Basic credentials (the CUCM user and password the user typed) and the key,
  dial or text command. The phone validates the credentials against its own Authentication URL.
- **TLS:** phones use self-signed certificates, so for HTTPS the plugin accepts the server
  certificate **for the typed host only** (`handleChallenge:completion:`). It does not accept
  certificates for any other host, and the login is sent only to that host.
- **Everything else has no network code:** the highlighter, the parsers, the extractor and the
  settings never open a connection. There is no update check, no telemetry and no fixed URL in the
  source.

## Credentials

- The password is kept in the **macOS Keychain** (service `SmartHighlight Phone Control`) only when
  the user ticks "Remember in Keychain". Otherwise it is held in memory while connected and is not
  written to disk.
- The settings file `SmartHighlight_phone.json` stores the phone host, the user name, the HTTPS flag
  and the remember flag. It never stores the password.
- While connected, the password is also kept in memory as part of the Basic `Authorization` header.

## Programs it runs

All with an absolute path and an argument array. No shell is used.

| Program | When |
|---|---|
| `/usr/bin/ditto`, `/usr/bin/tar`, `/usr/bin/gzip`, `/usr/bin/bsdtar` | extracting `.zip`, `.tar`, `.tar.gz`/`.tgz`, `.gz` |
| `/opt/homebrew/bin/7z`, `/usr/local/bin/7z`, `/usr/bin/7z`, `/opt/homebrew/bin/unar`, `/usr/local/bin/unar`, `/usr/bin/unar` | `.7z` and `.rar`, only if installed |
| `/bin/chmod -R u+w <extracted folder>` | after extraction, so the extracted files are writable |
| `/usr/bin/openssl x509` | only as a fallback if the macOS Security framework cannot decode a certificate |

The 7z and unar paths are Homebrew install locations. The plugin runs whichever it finds first.
Extraction limits: gzip output is capped at 2 GB, and archives inside archives are followed to a
depth of 50.

## Files it reads and writes

- **Plugin config folder** (`NPPM_GETPLUGINSCONFIGDIR`, normally
  `~/Library/Application Support/Nextpad++/plugins/Config/`): `SmartHighlight_highlights.json`,
  `_scopes.json`, `_settings.json`, `_palette.json`, `_phone.json`, and `SmartHighlight_presets/*.cch`.
- **One-time migration:** earlier builds saved these files in `~/.notepad++/plugins/Config`. On first
  start the plugin copies them to the folder above and never overwrites a file that already exists.
- **Plugin folder:** the toolbar icons `shl_panel`, `shl_phone` and `shl_extract` (`.png` and
  `_dark.png`) are created on first launch if missing. Existing files are not overwritten.
- **UDL file:** `CiscoCollab.xml` in the host's `userDefineLangs` folder, only when the user runs
  "Install/Update Cisco Language (UDL)".
- **Extraction:** it writes the extracted files next to the archive the user selected. The selected
  archive is moved to the Trash, deleted or kept, as chosen in Settings. Archives and loose `.gz`
  files found inside the extracted folder are deleted after they are unpacked.
- **Temporary file:** a PEM file in the system temp folder, only for the `openssl` fallback, deleted
  straight away.
- **Files the user picks:** open and save dialogs for keyword lists (`.cch`, `.json`) and archives.
- **Highlighting** reads the text of the open document. The text never leaves the plugin.
- **Opening a folder:** after extraction it opens the output folder in Finder.

## Hooks into the host

- **Editor right-click menu:** the plugin replaces `menuForEvent:` on the editor view classes at
  runtime (found by inspecting the clicked view) and wraps the menu delegate, to add a
  "SmartHighlight" submenu. This is needed because the host's plugin API has no context-menu
  extension. It adds menu items and does not read the menu's contents beyond finding the host's
  editor menu.
- **Mouse monitor:** a local event monitor watches mouse-down events in the host's windows only to
  find the editor view for the hook above. It does not read, record or store them.

## Not done

- No code signing or notarization of the binary by the author.
- Phone Control is a prototype and has been tested on a Cisco CP-8811 only.
