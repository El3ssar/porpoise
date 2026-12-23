# External writes and remount persistence

This is a future lab protocol. No real mount has been tested here. Run only the
offline checker in this checkout. Never attach test images on the affected
macOS 27.2.1 host. [Desktop Mode verification](../DESKTOP-MODE.md#verification)
records a Launch Services association with `/` during testing. The cause remains
uncertain and separate app preferences cannot isolate those system registries.

## Offline synthetic example

Save this **synthetic NTFS example** as `receipt.json`. All observations and
hashes are invented. Run `python3 scripts/check-mount-evidence.py receipt.json`.
Exit zero means the fields agree. A nonzero exit rejects the input. Neither
outcome establishes actual filesystem behavior or authorizes release.

```json
{
  "format": "ntfs",
  "project": "xntfs",
  "revision": "2da1fc6ae4afc2487f6fba70fc02420af0fca0cc",
  "synthetic": true,
  "imageSHA256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
  "volumeID": "fixture-A",
  "reopenedVolumeID": "fixture-A",
  "mountID": "session-1",
  "remountID": "session-2",
  "activeDriver": "xntfs",
  "reopenedDriver": "xntfs",
  "writer": "external",
  "flushed": true,
  "closed": true,
  "disposable": true,
  "isolated": true,
  "unmounted": true,
  "writable": true,
  "clean": true,
  "bytes": 513,
  "readBytes": 513,
  "writtenSHA256": "abcdef01abcdef01abcdef01abcdef01abcdef01abcdef01abcdef01abcdef01",
  "readSHA256": "abcdef01abcdef01abcdef01abcdef01abcdef01abcdef01abcdef01abcdef01"
}
```

For a synthetic ext4 example use `ext4`, set the project and both drivers to
`xlinuxfs` and use revision `f9da28e8cfdf6a4574a31e8baa9ba1811ef4c2e4`.
Keep each fixture in its own file. The checker accepts only this exact set of
unique keys. Real claims, release fields and mixed routes are rejected.
Never relabel a real run as synthetic. The checker cannot authenticate the
writer, resolve IDs, inspect an image or verify that events occurred.

## Future lab prerequisites

1. Obtain authorization for a fresh disposable macOS runner and a signed
   candidate supplied with Porpoise. Record run ID, operator, UTC times, OS
   build, architecture, clean snapshot ID, installer and binary SHA-256,
   source revision, engine build, signing team, module bundle ID, provisioning
   and activation evidence. Record the normal user consent flow. Stop if the
   candidate requires manual Terminal setup, an unrelated installation or
   bypassing platform protections.
2. Use a new snapshot per format, OS and attempt. Exclude host shares, user
   accounts with real data, physical media passthrough and other filesystem
   products. Capture the baseline mount table and registered and active
   handlers. Reject an environment containing Paragon extFS, TT NTFS Native,
   fuse-t or other competing third-party handlers. On a separate clean
   snapshot without the candidate, record what macOS alone does with a
   sacrificial copy. Keep that control separate from the write run.
3. Prepare one fresh raw single-volume image per run on an isolated reference
   system. Record creation tools, options, size, unique label and serial or
   UUID. Seed a known file and record its hash and metadata. Cleanly detach,
   preserve the immutable original and verify a single writable working copy
   against its pre-attach SHA-256 (`imageSHA256`). Record its exact path and
   file identity. Exclude overlays and concurrent attachments.

| Format | Preflight and comparison |
| --- | --- |
| NTFS / xntfs | On Windows verify clean shutdown, no hibernation or dirty flag. Record volume serial, ACLs and a seeded alternate data stream with its own hash. Verify the stream survives. |
| ext4 / xlinuxfs | On Linux record UUID, feature masks and journal state. Require supported features and no pending recovery. Seed a hard link and symlink and record targets, link counts, UID, GID and modes. Verify these survive. |

Stop on ambiguous identity, unsupported features or uncertain health. Use
separate expendable fixtures for negative tests such as dirty NTFS or ext4
requiring journal replay. Record refusal or read-only behavior. Never force
writes or repair the evidence to obtain a pass.

## One attended run

1. Mount the working copy through the candidate's normal UI. Save raw
   attachment events mapping the backing file to the device, volume identifier
   and kernel mount entry under `/Volumes`. Record flags, filesystem type and a
   unique session ID tied to the timestamped mount event. Correlate system
   mount and FSKit logs for that device and session with the serving process,
   signed module identity and build manifest. A mount path, format name or
   enabled extension alone cannot identify the driver. Stop before writing
   if native NTFS won, another handler served the mount, attribution is
   incomplete, the volume is read-only or the path resolves elsewhere.
2. In an independent unprivileged test app, generate a fresh random filename
   and 65,537 unpredictable bytes from the OS random source. Retain the bytes,
   length and SHA-256 outside the image. Record app identity, PID, user,
   resolved path and timestamps. Create exclusively through ordinary file
   APIs on the mounted volume. Verify the open descriptor belongs to that
   mount. Exclude Porpoise helpers, private provider URLs and raw image edits.
   Log write results until all bytes are accounted for, flush user buffers,
   require successful `fsync` and close, then capture file metadata and quit
   the writer. Fail on any I/O error or incomplete write.
3. Release handles, request a normal unmount and detach. Save completion
   events and before/after mount tables showing the mount and device gone.
   A busy volume, forced eject or missing event invalidates the run. Hash
   the detached working image again. Its contents should have changed.
4. Verify that post-write hash before reattaching the same working file.
   Remount through the same UI and repeat the entire attribution check.
   Require the same stable volume ID and candidate driver with a distinct
   mount event and session ID. Device names and mount paths can be reused.
   Start a fresh external process, reopen by path, read to EOF and compare
   bytes directly, length and independently computed SHA-256. Compare name,
   type, size, modification time at filesystem precision, permissions and
   seeded data against the recorded expectations. Log all differences.
5. Cleanly unmount and detach again. Preserve the final image and hash.
   On independent Windows for NTFS or Linux for ext4, verify a byte-identical
   copy and inspect it read-only with native tools, excluding repair and
   journal replay. Repeat content, metadata, format-specific and filesystem
   health checks. Save tool versions, raw output and errors. Missing evidence,
   unexpected changes or failed native readback preclude a pass.

## Review and cleanup

Retain successful and failed runs separately in access-controlled storage.
Preserve original images, final copies, payloads, logs, screenshots, event
timeline and a SHA-256 manifest outside the runner. Record transfers and
verify hashes after export. An independent reviewer must reconstruct the
image and volume mapping, both driver assignments, session break, external
write and native readback from raw records. Record reviewer, date, limitations
and outcome per format and build. Even a verified write leaves distribution
and release decisions open.

On success or failure close lab apps and detach only verified lab devices
normally. If identity is uncertain or detachment fails, isolate the runner
for review without forcing cleanup. After evidence preservation, record
candidate removal and handler state, destroy scratch copies and revert or
discard the disposable environment. Verify no lab attachments remain.
