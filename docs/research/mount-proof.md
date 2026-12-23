# M2 decision on system-wide writes

Hold NTFS and ext4 independently. Neither driver ships through the reviewed
recipe. Persistent writes by another app remain unverified for both formats.
No engine is selected, no release is qualified and neither M7 nor M8 advances
automatically. Reopen each decision only on evidence for that format.

## Reproduce the packaging finding

From the checkout root run `python3 scripts/mount-readiness.py --root .`.
Exit zero reproduces the block. Each JSON entry should identify the project,
engine and revision cited below, with `status: "blocked"`, `release: false`
and these SHA-256 values in `evidence`.

| Input | SHA-256 |
| --- | --- |
| [Package.swift](../../Package.swift) | `ae44ec70f9410c50734c13cbbbfb6f3f2e46f8bb095ca5ab2c0998c23f349051` |
| [scripts/make-app.sh](../../scripts/make-app.sh) | `7b69aa479a7c9fec412f35b69b2dbc7d3bb21971e9df18516785b865fdc73522` |
| [Resources/Porpoise.entitlements](../../Resources/Porpoise.entitlements) | `a704f8a07f376aa05fd749bd892371b6f9964ddd5c792e9df9c1aecc8e4332dd` |

This is not a full inventory. The diagnostic reads only those three files.
Missing or changed inputs, new module or profile markers and loss of either
signing marker require reinspection on nonzero exit. Even an unrelated edit
invalidates a pin. No exit code proves writes. A separate pipeline or a change
inside a copied binary could escape detection. Inspect the actual artifact
and its provenance before relying on any new route.

The manifest declares app, helper and CLI products. PorpoiseFileSystem is
an internal target depending on core and helper code. The recipe builds
the arm64 app and CLI, copies the committed helper, Sparkle and utilities,
then signs nested code and the host. Its volume viewer registration does
not install a filesystem. Neither an FSKit module build nor an external
driver import appears in those steps. The conclusions below follow from
that assembly and signing sequence, beyond the absence of marker strings.

The supplied macOS 27.2.1 arm64 observations include an FSKit SDK and zero
valid identities in the default keychain search. Other keychains and teams
remain unknown. Paragon extFS, TT NTFS Native and fuse-t components could
confound attribution. Presence proves neither activation nor reuse rights.
No authorized profile or clean runner was supplied. Keep image tests off
this host given the [Launch Services incident](../DESKTOP-MODE.md#verification).
The cause remains uncertain. No mounts were attempted for this decision.

## ntfs — blocked

Pinned xntfs at `2da1fc6ae4afc2487f6fba70fc02420af0fca0cc` with ntfs-3g.
The [README](https://github.com/HuanchuanTech/xntfs/blob/2da1fc6ae4afc2487f6fba70fc02420af0fca0cc/README.md),
[build guide](https://github.com/HuanchuanTech/xntfs/blob/2da1fc6ae4afc2487f6fba70fc02420af0fca0cc/docs/build.md)
and [license](https://github.com/HuanchuanTech/xntfs/blob/2da1fc6ae4afc2487f6fba70fc02420af0fca0cc/LICENSE)
are upstream evidence. Porpoise writes remain unverified.

### Blocker

Run `python3 scripts/mount-readiness.py --root .` and compare `ntfs` to
the pins above. Expect xntfs, ntfs-3g, blocked and release false.
Package.swift declares neither the module nor engine dependency.
scripts/make-app.sh builds and embeds neither an xntfs extension nor
ntfs-3g. A native readable mount could therefore mask the missing writer.

### Signing

The self-signed Porpoise Signing identity and ad hoc fallback supply no
module provisioning profile. Resources/Porpoise.entitlements only disables
library validation. Require a reproducible xntfs build with ntfs-3g and
an authorized team's signed extension, matching bundle ID, effective
`com.apple.developer.fskit.fsmodule` and authorizing profile, or verify
those properties on an intact redistributable vendor package.

### Redistribution

Review the reported GPLv2 xntfs terms separately from the exact ntfs-3g
build and dependencies. Require a documented boundary with GPL-3.0-or-later
Porpoise, version and exception analysis, corresponding source, notices
and clearance for the proposed binary delivery and updates.

### Consent

Record affirmative module activation and cancellation. Require a supported
UI path and verify which driver wins on every mount.

| macOS | Upstream expectation and open test |
| --- | --- |
| 15.0–15.3 | Below the 15.4 module floor. Keep the feature unavailable at the app's 15.0 minimum. |
| 15.4 and later 15.x | Native NTFS may win. A Terminal workaround fails the product requirement. |
| 26 | Supported devices may auto-mount. Test Disk Utility manual mounting and driver selection separately. |
| 27 | Test the reported explicit in-app flow including raw single-volume NTFS images. |

### Removal

Prove clean eject, deactivation and removal of the supplied xntfs component.
After restart confirm baseline native handling returns with no stale
registration or changes to independently installed drivers.

### Costs

Obtain the maintainer's signing and renewal cost or a vendor redistribution
quote for xntfs and ntfs-3g. Neither a waiver nor zero end-user charges are
verified. A separate paid NTFS tool fails the goal.

### Retest

A reviewed installer containing the authenticated module, engine and profile
would overturn the packaging finding. Verify fresh install, update, rollback,
consent, removal, terms and costs before clearing distribution. Separately
follow [the lab protocol](mount-lab.md) on a clean disposable runner. Prove
xntfs served the same volume in two distinct sessions. Have another app save
random bytes under `/Volumes`, flush and close, unmount and detach, reattach
and remount, then reopen and compare bytes, length, SHA-256, ACLs and seeded
alternate data streams. Require independent Windows readback and health
checks. Test refusal or read-only handling for dirty or hibernated media
including Fast Startup. Native takeover or uncertain health prevents a pass.

## ext4 — blocked

Pinned xlinuxfs at `f9da28e8cfdf6a4574a31e8baa9ba1811ef4c2e4` with Linux via LKL.
The [README](https://github.com/HuanchuanTech/xlinuxfs/blob/f9da28e8cfdf6a4574a31e8baa9ba1811ef4c2e4/README.md),
[build guide](https://github.com/HuanchuanTech/xlinuxfs/blob/f9da28e8cfdf6a4574a31e8baa9ba1811ef4c2e4/docs/build.md)
and [license](https://github.com/HuanchuanTech/xlinuxfs/blob/f9da28e8cfdf6a4574a31e8baa9ba1811ef4c2e4/LICENSE)
describe a candidate. Porpoise writes remain unverified.

### Blocker

Run `python3 scripts/mount-readiness.py --root .` and compare `ext4` to
the pins above. Expect xlinuxfs, LKL, blocked and release false.
Package.swift has no xlinuxfs module or LKL dependency. The app and CLI
builds and helper copies in scripts/make-app.sh supply neither the extension
nor a Linux filesystem engine. An unrelated extFS installation cannot fill
that delivery gap.

### Signing

Neither Porpoise Signing (self-signed) nor the ad hoc fallback provisions
xlinuxfs. Resources/Porpoise.entitlements only disables library validation.
Require a reproducible LKL build and signed module from an authorized team
or an intact authorized vendor distribution. Match the module ID and
effective `com.apple.developer.fskit.fsmodule` to its provisioning profile.

### Redistribution

Review the reported GPLv2 xlinuxfs license, Linux/LKL sources, configuration,
patches and binary dependencies individually. Document linking and process
boundaries with GPL-3.0-or-later Porpoise, applicable exceptions, notices,
corresponding source and approval for delivery and updates.

### Consent

Capture activation, denial and retry through ordinary UI. Distinguish device
recognition from image attachment and verify the serving module.

| macOS | Upstream expectation and open test |
| --- | --- |
| 15.0–15.3 | Porpoise starts at 15.0. Gate out this module below 15.4. |
| 15.4 and later 15.x | Supported devices may auto-mount. Images may need Terminal, which disqualifies that workflow. |
| 26 | Test device auto-mount independently. The same Terminal risk remains for images. |
| 27 | Verify reported in-app raw image and explicit device mounts independently. |

### Removal

Demonstrate clean unmount before disabling xlinuxfs. Remove its owned
module and LKL payload, restart and compare handler registrations and
running services with the baseline. Preserve unrelated installations.

### Costs

Confirm team renewal or vendor fees, LKL maintenance and source delivery
costs. Waivers and end-user pricing remain unknown. Requiring a separate
paid ext4 installation would leave the hold in place.

### Retest

Inspect a reproducible installer carrying the signed xlinuxfs module,
matching LKL build and authorized profile to disconfirm the package gap.
Verify terms, costs, fresh activation, upgrade, rollback and removal.
For the separate write decision use [the lab protocol](mount-lab.md) on
a clean disposable runner. Record supported feature masks and clean journal
state. Require refusal or read-only behavior for unknown incompatible
features or pending recovery. Attribute both distinct mount sessions to
xlinuxfs on the same UUID. Have another app save random bytes under
`/Volumes`, flush and close, unmount and detach, reattach and remount.
Compare reopened bytes, length, SHA-256, ownership, permissions, hard links
and symlinks. Require independent Linux readback and health checks without
journal replay. Unexpected metadata changes invalidate the result.

## Route — Self-signed

- Signing — The private [Porpoise Signing setup](../../scripts/setup-signing.sh) and `-s -` fallback lack FSKit authorization for either NTFS or ext4. To ship our own modules, obtain an authorized team and validate each signed module against its profile and [Apple entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.fskit.fsmodule). Membership alone cannot establish approval.
- Redistribution — Review each adapter and engine combination, including source obligations and binary provenance. Test identity migration against existing privacy grants and helper trust.
- OS coverage — Gate both candidates at 15.4 and qualify each workflow above per OS build. Signing cannot resolve native NTFS precedence.
- Consent — Demonstrate explicit enablement, denial and recovery for each module without Terminal or expanded helper privileges.
- Removal — Verify clean eject, disablement, uninstall and rollback across a signing identity change, including previously granted access.
- Costs — Check annual maintainer fees and any waiver against [Apple membership options](https://developer.apple.com/support/compare-memberships/). Local pricing and eligibility are unconfirmed. A paid service needs a policy decision. Users should need no developer membership.

## Route — Already signed

- Signing — Obtain a versioned vendor host and module for NTFS or ext4. Verify hashes, signer, profile, entitlement and distribution acceptance on clean macOS. Preserve vendor signatures and confirm the supported installation layout.
- Redistribution — Require documented permission for bundling and automated delivery, source compliance, update ownership and a revocation plan. A public download alone settles none of these.
- OS coverage — Obtain the exact vendor support matrix and test each build. For the pinned projects retain the 15.4 floor and distinguish images from devices.
- Consent — Show the vendor identity and activation prompts within a Porpoise-supplied flow. Reject separate procurement or manual Terminal setup.
- Removal — Track installation ownership, test rollback and remove only owned components after eject. Preserve pre-existing vendor installs.
- Costs — Obtain maintainer licensing, support and renewal quotes and written end-user terms. Vendor signing may shift costs. No free redistribution or exemption is established.

## Route — macFUSE

- Signing — Verify the signed backend and each filesystem adapter. Check FSKit provisioning for that backend or kernel extension approval for the kernel path. Require a writable NTFS engine and an independently validated ext4 engine.
- Redistribution — Recheck the [binary license](https://github.com/macfuse/macfuse/blob/release/macfuse/LICENSE.txt) for commercial bundling and automated installation, including any exception. Review source builds and engines separately. [Prior research](filesystem-support.md) flags read-only ext4fuse and fuse-ext2 write safety concerns.
- OS coverage — The [backend comparison](https://github.com/macfuse/macfuse/wiki/FUSE-Backends) cited in prior research puts FSKit at 15.4+ with limitations. Verify capabilities and kernel support per OS and architecture before claiming any 15.0 coverage.
- Consent — Capture backend-specific approvals. Kernel use may require security changes or restart on Apple silicon. Do not assume Reduced Security for FSKit or rely on protection bypasses.
- Removal — Prove safe eject, adapter removal and backend rollback without breaking other consumers of a shared installation.
- Costs — Confirm maintainer binary licensing or exception in writing, plus integration and support costs. Verify any user fee separately and reject a required paid add-on.

## Route — User-space

- Signing — An isolated process could host NTFS or ext4 and export a local share to a macOS client. Verify signed service provenance, device access and actual namespace integration. A private provider or direct image editor fails the goal.
- Redistribution — Inventory the server, engines and any guest runtime. Review every binary, license, source obligation and update path even across process boundaries.
- OS coverage — No supported matrix is established. Test 15.0, 15.4, 26 and 27 for local mount visibility, locking, metadata fidelity, flush durability and reconnect behavior.
- Consent — Require explicit per-volume opt-in, authenticated local-only access, exclusive backing storage and safe denial. Reject network exposure or manual setup.
- Removal — Demonstrate draining writes, unmounting clients, stopping the service and removing owned credentials, registrations and runtime without losing volume data.
- Costs — Estimate maintainer engineering, resource and support burden. Confirm runtime royalties and user pricing independently. Isolation supplies no fee exemption.

## Evidence required for reconsideration

Start with a documented signing or vendor delivery offer per format and a
review of actual terms against the [existing no-paid-maintainer-services
policy](filesystem-support.md). No spending or policy exception is authorized.
The alternative routes remain proposals until backed by their own artifacts
and equivalent driver attribution, including the backing engine for a share.

Require independent factual review of the pinned sources, package, rights
and cost evidence for each route. For writes, retain the original image hash,
raw device mappings, signed driver logs, external writer records, session
break and native readback for independent provenance review. The synthetic
receipt checker establishes field consistency only. Even a verified image
pass applies only to the tested configuration. Physical devices, interruption,
full disks, concurrency and recovery still require separate qualification
and an explicit decision before any milestone change.
