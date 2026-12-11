# CirriusImpact Koha Plugin v1.3.16

**Release date:** 2026-12-11

**GitLab:** https://smsgit2.cgsis.com/tcr/koha-plugin-cirriusimpact/-/releases/v1.3.16
**GitHub:** https://github.com/netechsys/koha-plugin-cirriusimpact/releases/tag/v1.3.16

This release includes the configuration and callback hardening from 1.3.15. 1.3.15 was not published on its own.

## Summary

Status and content callbacks require the Define notices permission. Configure changes require a posted form with a CSRF token. SFTP uploads use a pinned server host key. If that key or the client private key is missing, install and upgrade fill them in.

## Changes

- The status and content API routes require an API user with Define notices (`tools` / `edit_notices`).
- Save, claim, install templates, and remove templates submit with POST, a CSRF token, and an `op` that starts with `cud-`. A GET request cannot change those settings. The comparison download stays a GET.
- Template values on the configure page are escaped. The SFTP password is not written back into the form. A blank password field keeps the saved password.
- If Koha encryption is unavailable, configuration is not stored in plaintext.
- Notice CSV files are written in a private directory. The working copy is removed after the upload. Archive copies older than the retention window are deleted. The window defaults to 14 days and can be set from 1 to 365.
- SFTP no longer accepts a new server host key on first use. The upload uses the pinned key. The port still defaults to 222.
- If the host key is empty, install and upgrade ask the configured SFTP server for its key and store it. A key that is already saved is left as it is. If the server cannot be reached, the upgrade still finishes and the upload stays blocked until a host key is saved.
- If no private key path is saved, install and upgrade create an ed25519 key in a private directory and store the path. Configure shows the matching public key. Install that public key on the SFTP account before key login works. A saved password is still sent.
- A hold callback id has to match the whole number. `hold: 12` does not update the notice for `hold: 123`. The same rule applies to `reserve_id`.

## Upgrade

Upload `koha-plugin-cirriusimpact-v1.3.16.kpz` via **Koha Administration → Plugins**. Confirm the API user that reports notice status has Define notices. After upgrade, open Configure and confirm the host key is filled. Copy the public key onto the SFTP account when you want key login. Password login keeps working until then.
