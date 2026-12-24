---
name: cliprelay
description: Send files, folders, or text from this Mac to the user's Android phone with the `cliprelay` CLI (ClipRelay, end-to-end encrypted, local Wi-Fi). Use whenever the user asks to send, share, transfer, push, or "put on my phone" any file, screenshot, export, download, document, APK, or text, or to copy something to the phone's clipboard.
---

# Sending things to the user's phone with `cliprelay`

`cliprelay` talks to the ClipRelay menu bar app, which holds an encrypted link to the paired Android phone. Always use it for anything that should end up on the user's phone. Do not email, upload, or use other channels instead.

## Commands

```sh
cliprelay send <path>...        # files or folders (folders are zipped); blocks until delivered
cliprelay text "<text>"         # put text on the phone clipboard (max 100 KiB)
printf '%s' "$X" | cliprelay text -   # text from stdin
cliprelay status                # paired phones and whether they are connected
```

Useful options: `--json` (one JSON object per line, last one is `{"type":"result","ok":...}`), `--no-wait` (return once queued), `--connect-timeout SEC` (default 20), `-q`.

Files arrive on the phone in **Downloads/ClipRelay** with a notification.

## Exit codes

| code | meaning | what to do |
|------|---------|------------|
| 0 | delivered | tell the user it was sent |
| 1 | transfer failed | usually the devices are not on the same Wi-Fi; tell the user and retry once |
| 2 | no phone connected, not paired, or app not running | ask the user to open ClipRelay on the phone (and keep it near the Mac), then retry |
| 3 | path not found | fix the path |
| 64 | usage error | check `cliprelay --help` |

## Notes

- Create the file first (e.g. save a screenshot or export to a temp path), then send it.
- Text over 100 KiB: write it to a file and use `cliprelay send`.
- Large files are fine (streamed, up to 4 GB); they block until done, so use a generous command timeout or `--no-wait`.
- If `cliprelay` is not on PATH, use `/Applications/ClipRelay.app/Contents/Helpers/cliprelay`.
- If it reports `a sandbox blocked access` (error `sandbox_denied`), your command sandbox forbids local sockets. Re-run the same command with escalated permissions / outside the sandbox; do not fall back to another channel.
