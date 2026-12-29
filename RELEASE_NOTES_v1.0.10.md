# SmartHighlight (Cisco Collab) v1.0.10 Release Notes

Changes since 1.0.8, the last version offered in Plugin Admin. A 1.0.9 build was published only on the author's fork and was never in the catalog; everything in it is included here.

## New
- Phone Control panel (prototype) for Cisco IP phones: view the screen, send keys, dial, run macros, show text, join multicast audio.
- Toolbar buttons for the panel, Phone Control and Extract Archive.
- Right-click "SmartHighlight" submenu with five quick highlight colors; editable color palette (colors are now named Color 1 to Color 10).
- Solid highlight style (opaque background, white or dark text chosen for contrast), on by default; it can be turned off in Settings.
- Highlight presets (four built-in sets plus your own) and optional per-folder highlight lists.
- Hover tips for Q.850 causes and DTMF tuples.
- Files over 2 MB are highlighted around the visible window.
- Settings: what happens to the original archive after extraction (Trash / delete / keep) and a "Show diagnostic messages" switch.

## Changed
- DTMF names follow the CiscoCollab table (BestEffort / PreferOOB / Prefer2833 / PreferBoth; NoDTMF / OOB / RFC2833 / OOB + RFC2833 / UnknownDTMF).
- Certificates are decoded with the macOS Security framework (openssl is only a fallback).
- The Plugins menu has five items: Toggle Panel, Phone Control, Extract Archive, Clear Cisco Overlay, Install/Update UDL.
- Built with ARC; `build.sh` stamps version 1.0.10 and the test harness builds under ARC (43 assertions pass).
- The selected archive follows the Trash / delete / keep setting; archives and loose `.gz` files found inside the extracted folder are deleted once unpacked.
- Added SECURITY.md describing network use, external programs and files.

## Migration
On first start, files saved by earlier builds in ~/.notepad++/plugins/Config (scopes, settings, palette, phone settings, presets) are copied to the host's config folder. Existing files there are never overwritten.

## Known issues
- Phone Control is a prototype, tested on a CP-8811 only. That model refuses Key:Settings; use Applications. The phone must reach its CUCM Authentication URL (use an IP, not a short hostname).
- The host's Normal Text language claims .txt, so the CiscoCollab UDL does not apply to .txt unless langs.xml is edited.
- The Windows build does not include these changes.

## Compatibility
Nextpad++ 1.0.8 or later. Universal binary (arm64 + x86_64), macOS 10.13+.
