# Porpoise roadmap

See the [changelog](CHANGELOG.md) for released features and the [user guide](docs/USER-GUIDE.md) for instructions.

## Cloud accounts

- **Google Drive** is in preview. Google is reviewing the updated consent branding and demonstration. Until verification is complete, sign-in can show a warning or be limited.
- **Dropbox** is configured to allow additional users within its development limits. The production request is pending eligibility. Confirm sign-in with a second account and follow up on the [production review](docs/dropbox/SETUP.md#development-and-production-status).
- **[OneDrive](docs/onedrive/SETUP.md)** supports a user-supplied application ID on the current development branch. Register a shared public client for distributed builds and test personal and organizational accounts.
- **[Box](docs/box/SETUP.md)** uses a registration you provide on the current development branch. Check authorization, token renewal and account removal with a live account.

Before describing either new integration as tested on the live service, verify browsing, transfers, interrupted edits and reconnection with sample files. Local tests use simulated services.

## Open questions

- Which “Open in Finder” actions can macOS route to Porpoise?
- Which parts of the macOS Open and Save dialogs can a file manager extend?
- Could Porpoise browse partitions inside a disk image without starting a virtual machine?

These are research questions with no scheduled release.
