# CirriusImpact Koha Plugin

Version: **1.3.16**

Integrates Koha with CirriusImpact for SMS and voice patron notices (CSV export over SFTP).

## Docs

- [QUICKSTART.md](QUICKSTART.md) — get started after KPZ install
- [INSTALL.md](INSTALL.md) — install and configure
- [TEMPLATE_I18N.md](TEMPLATE_I18N.md) — multilingual notice templates (CLI)
- [NOTIFICATION_TYPES.md](NOTIFICATION_TYPES.md) — supported notice types
- [BYWATER_SUPPORTED_NOTICES.md](BYWATER_SUPPORTED_NOTICES.md) — ByWater-oriented notice list
- [CHANGELOG.md](CHANGELOG.md) — history
- [RELEASE_NOTES_v1.3.16.md](RELEASE_NOTES_v1.3.16.md) — pinned SFTP keys and notice-permission callbacks
- [RELEASE_NOTES_v1.3.14.md](RELEASE_NOTES_v1.3.14.md) — digest notices name two titles
- [RELEASE_NOTES_v1.3.13.md](RELEASE_NOTES_v1.3.13.md) — consortia CI templates or Library Existing
- [RELEASE_NOTES_v1.3.12.md](RELEASE_NOTES_v1.3.12.md) — CI templates selected by default
- [RELEASE_NOTES_v1.3.11.md](RELEASE_NOTES_v1.3.11.md) — auto-renewal digest lists only renewed items
- [RELEASE_NOTES_v1.3.10.md](RELEASE_NOTES_v1.3.10.md) — CI Defaults install on the normal notice
- [RELEASE_NOTES_v1.3.9.md](RELEASE_NOTES_v1.3.9.md) — notice upgrade and comparison download
- [RELEASE_NOTES_v1.3.8.md](RELEASE_NOTES_v1.3.8.md) — Configure Save, letter names, incremental notices
- [RELEASE_NOTES_v1.3.7.md](RELEASE_NOTES_v1.3.7.md) — production claim URL
- [RELEASE_NOTES_v1.3.6.md](RELEASE_NOTES_v1.3.6.md) — notice dates

## Features (summary)

- CSV export for CirriusImpact (SMS / voice; `messageText` on by default)
- Multi-item notices: incremental CHECKOUT / CHECKIN / RENEWAL / HOLDDGST and all-at-once PREDUEDGST / DUEDGST / AUTO_RENEWALS_DGST / ODUE* send one message; digests name two titles and then say how many more; plugin upgrade migrates untouched canned templates
- Notice dates follow Koha's `dateformat` preference (US `MM/DD/YYYY`, metric `DD/MM/YYYY`, …) on every notice; voice speaks the month name
- Configure: **Claim** install token, Connection (SFTP), **Branch services** matrix (SMS / CIXL / Outbound), Type 1 & Type 2 consortia
- Features: skip ODUE voice when SMS/email exists; include `messageText` in CSV
- REST callbacks for notice status (`sent` / `inprogress` / `failed`) require Define notices (`tools` / `edit_notices`)
- Uploads go through a Koha SFTP file transport (Administration → File transports, Koha 25.11+). Claim fills it in; older saved connections move to it on upgrade.
- CLI template installer (`install_message_templates.pl`) and **Configure → Install notice templates** — choose CI templates or Library Existing, then system default or consortia branches. Remove / revert uses the same choices. `--consortia-content=ci-templates` writes the canned notices on consortia branches.

## Support

https://smsgit2.cgsis.com/tcr/koha-plugin-cirriusimpact/-/releases
