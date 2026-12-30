# Connect Box to Porpoise

Box requires a client ID and secret to [exchange and refresh tokens](https://developer.box.com/guides/authentication/oauth2/without-sdk/).
A secret packaged in a public download could be copied by anyone. Porpoise uses a registration you control instead.
Set it up once on your Mac, then authorize each Box account in the browser.

## Create and configure the application

1. Sign in to Box and open the [Developer Console](https://app.box.com/developers/console). Choose **New App**, then
   **User** (OAuth 2.0 user authentication) as the type, name it (for example "Porpoise"), and **Create**
   ([OAuth 2.0 setup](https://developer.box.com/guides/authentication/oauth2/oauth2-setup/)).
2. On **Configuration → OAuth 2.0 Redirect URIs**, add exactly:

   ```text
   http://127.0.0.1/oauth/callback
   ```

   Box lets a loopback redirect use any port as long as the scheme, host, path and query match, and allows `http` only
   for loopback addresses. Porpoise listens on a free ephemeral port, so this one entry covers every sign-in. Use
   `127.0.0.1`, not `localhost`: that is the address Porpoise listens on and sends as `redirect_uri`.
3. Under **Application Scopes**, check only **Read and write all files and folders stored in Box** (`root_readwrite`).
   It covers browsing, search, download, upload, edit save-back, moving to and restoring from the trash, and items
   others shared with the person (they appear in All Files once accepted). Leave every admin, user, group, webhook
   and enterprise scope unchecked.
4. Copy the **Client ID** and **Client Secret** from **Configuration → OAuth 2.0 Credentials**. Do not create JWT keys
   or a client-credentials grant; Porpoise doesn't use them.

Box enterprises can restrict which applications their users may authorize (Admin Console → Integrations → Platform
Apps Manager). Someone in such an enterprise sees an authorization error until their administrator enables Porpoise.
That approval, and any publishing to the Box App Center, are operator or customer actions outside this repository.

## Connect on your Mac

1. Open **Porpoise → Settings → Accounts & Servers → Show Sign-in Configuration** and choose **Box Registration…**.
2. Enter both values from Box and save. Porpoise stores the secret in macOS Keychain.
   Keep the secret out of shared files, screenshots and support requests.
3. Open **Connect**, choose **Box**, sign in on Box’s website and approve access.
4. Open **All Files** in Porpoise. Test with a sample file before moving important work.

If the browser refuses the connection, check the redirect URI and your organization’s app policy.
If you need to change registrations, finish pending edits and transfers and disconnect your Box accounts first.
Removing local registration details does not delete your application at Box.

## What the engine does on the wire

- Sign-in: `https://account.box.com/api/oauth2/authorize` with `response_type=code`, `state`, `redirect_uri` and a PKCE
  challenge, then `https://api.box.com/oauth2/token` with the client ID and secret. Box refresh tokens are single use:
  each refresh's new one replaces the stored one. Signing out revokes the refresh token at
  `https://api.box.com/oauth2/revoke` (best effort) and removes local account data. The separate app registration remains available.
- Bearer tokens go only to `api.box.com` and `upload.box.com`. A download is a redirect from `/files/{id}/content` to a
  pre-authenticated `dl.boxcloud.com` URL. Porpoise reads the redirect without following it and fetches the bytes
  without the bearer. Events use a secure Box realtime endpoint without the bearer, or periodic checks through the API. Download URLs are
  kept in memory only. Chunked upload session IDs are kept in the credential store, never in journals.
- Changes come from the user's event stream (`/events`, starting at `now`) and Box's long poll. Deleting moves items to
  Box's trash and Undo restores them; Box refuses a restore when the name is taken, so nothing is replaced.

## Validation boundary

Automated tests use `scripts/fake-box-server.py` and memory credentials only. This guide and the wire contracts were
checked against Box's developer documentation, not by registering an application or probing a real account.
Registration and any operator-approved real-account acceptance remain operator actions.
