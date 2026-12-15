## Unreleased

### Uploads use Koha file transports
- **CHANGED:** Requires Koha 25.11. Notice files are uploaded through the SFTP file transport selected on Configure (Administration → File transports). Host, port, login and upload directory live on the transport.
- **CHANGED:** Only SFTP transports can be selected. FTP would send patron names and phone numbers in clear.
- **CHANGED:** Claim / Re-claim writes the Portal's SFTP host, username and password into the selected transport, or creates one named CirriusImpact.
- **CHANGED:** The saved host, username, password (or private key file) and port move to a new CirriusImpact transport the first time the plugin needs them, and are then removed from the plugin's settings. `CirriusImpact_SFTP_DIR`, if set, becomes its upload directory.
- **REMOVED:** The host key, private key path and port fields on Configure, and fetching the host key and creating a client key on install and upgrade.

## 1.3.16 - 2026-12-11

### SFTP keys are filled in on upgrade
- **ADDED:** If the host key is empty, upgrade asks the configured SFTP server for its key and stores that key. Later uploads keep using the pinned key.
- **ADDED:** If no private key path is saved, upgrade creates an ed25519 key in a private directory and stores the path. The configure page shows the matching public key. A saved password is still used.
- **DOCS:** RELEASE_NOTES_v1.3.16, INSTALL, QUICKSTART, README, BYWATER_SUPPORTED_NOTICES.

## 1.3.15 - 2026-12-11

### Configuration and callback hardening
- **SECURITY:** The status and content API routes require a logged-in API user with the Define notices permission (`tools` / `edit_notices`).
- **SECURITY:** Configure forms submit with POST, a CSRF token, and an `op` value that starts with `cud-`. A GET request can no longer save, claim, install, or remove notices.
- **SECURITY:** The SFTP password is not written back into the page. A blank password field keeps the saved password.
- **SECURITY:** Template values on the configure page are escaped.
- **SECURITY:** A hold callback id has to match the whole number. `hold: 12` no longer updates the notice for `hold: 123`.
- **SECURITY:** If Koha encryption is unavailable, configuration is not stored in plaintext.
- **SECURITY:** Notice CSV files are written in a private directory, the working copy is removed after the upload, and archive copies older than the retention window (14 days unless changed) are deleted.
- **CHANGED:** SFTP no longer accepts a server host key on first use. Paste the host key on the configure page. An SSH private key path can be used together with the password. The port still defaults to 222.

## 1.3.14 - 2026-12-02

### Digest notices name two titles
- **FIXED:** AUTO_RENEWALS_DGST keeps items whose renewal succeeded with `auto_renew_final` or `auto_unseen_final`. Those are successful renewals. The export still lists every renewed item.
- **CHANGED:** Digest notices (AUTO_RENEWALS_DGST, PREDUEDGST, DUEDGST, HOLDDGST, ODUE, ODUE2, ODUE3) name two titles and then say how many more, in English, Spanish, and French, SMS and phone.
- **UNCHANGED:** A library that edited a notice keeps that wording and is listed for review.
- **DOCS:** RELEASE_NOTES_v1.3.14.

## 1.3.13 - 2026-11-02

### Consortia can install CI templates or Library Existing
- **CHANGED:** Configure → Install notice templates asks two questions: what to write (CI templates or Library Existing) and where (system default, branches enabled in Branch services, or named Koha branchcodes). Consortia is no longer wrap-only.
- **CHANGED:** Remove / revert uses the same two choices. A canned install on a branch restores the archived notice, or deletes the row when that install created it.
- **ADDED:** CLI `--consortia-content=ci-templates` writes the canned notices on the consortia branches. Omit it and those branches still wrap the existing text.
- **DOCS:** RELEASE_NOTES_v1.3.13.

## 1.3.12 - 2026-11-02

### CI templates is the default notice install
- **CHANGED:** Configure → Install notice templates selects **CI templates** by default. That mode writes the canned CirriusImpact notices onto the normal SMS and phone letters.
- **CHANGED:** The wrap-existing mode is labeled **Library Existing**. It keeps the library's current notice wording and wraps it for export.
- **DOCS:** RELEASE_NOTES_v1.3.12.

## 1.3.11 - 2026-10-23

### Auto-renewal digest lists only renewed items
- **CHANGED:** AUTO_RENEWALS_DGST SMS and phone notices (English, Spanish, and French) skip checkouts with `auto_renew_error`. The message and the exported item list include only items that were renewed.
- **UNCHANGED:** A library that edited this notice keeps its wording and is listed for review. The shipped digest is rewritten on upgrade.
- **DOCS:** RELEASE_NOTES_v1.3.11.

## 1.3.10 - 2026-10-22

### Notice install writes CI Defaults onto the normal letter
- **CHANGED:** CI templates mode installs the canned CirriusImpact notices on the normal letter (the SMS and phone tabs of CHECKOUT, CHECKIN, and the rest) and keeps that notice's name. It no longer creates a separate `CODE-CI` letter.
- **ADDED:** The previous notice text is archived, so Remove / revert restores it. A row this install created is deleted. Older `CODE-CI` sample rows are still deleted.
- **ADDED:** Defaults and Consortia install leave a notice unchanged when its wording cannot list every item, and the comparison download shows the sentence that notice would send beside the sentence the recommended notice would send.
- **DOCS:** RELEASE_NOTES_v1.3.10.

## 1.3.9 - 2026-10-15

### Notice upgrade no longer flags shipped templates
- **FIXED:** Upgrading from v1.3.5–v1.3.7 no longer lists the shipped CHECKOUT, CHECKIN, RENEWAL, HOLDDGST, PREDUEDGST, AUTO_RENEWALS_DGST, and ODUE notices as locally edited. Those rows are the previous canned text and are rewritten to the current templates, including `[% borrower.borrowernumber %]`.
- **FIXED:** A wrapped notice keeps the library's wording. The patron id tag is corrected, and a CHECKOUT, CHECKIN, RENEWAL, or HOLDDGST wrap whose repeat markers were inside the sentence is rebuilt from the archived original.
- **UNCHANGED:** A notice whose wording is not a shipped CirriusImpact template stays in place and is still listed for review.
- **ADDED:** Configure offers a comparison download for those notices: the library's message, the recommended message, and the edits that make the title and date export correctly.
- **DOCS:** RELEASE_NOTES_v1.3.9.

## 1.3.8 - 2026-10-15

### Configure, claim, and notice installer
- **FIXED:** Configure **Save** was outside the form because Install templates nested a second form inside it. Message Text and the other feature fields now submit with Save.
- **FIXED:** A loopback Bootstrap API URL is rejected. Claim stays on `https://configportal.cgsis.com/koha-bootstrap/v1/claim`.
- **CHANGED:** **Include messageText** is on when it has never been saved. Uncheck and Save to leave the column empty. A claim does the same unless the library config is explicitly off.
- **FIXED:** The installer no longer rewrites `letter.name` or `letter.title` on update. New rows copy the name already used for that letter code, and every transport of the code is kept on one name.
- **FIXED:** A transport with no existing notice gets the canned template instead of being skipped.
- **FIXED:** Wrapping CHECKOUT, CHECKIN, RENEWAL, or HOLDDGST rebuilds the letter so the `----` repeat stays outside the SMS/phone sentence.
- **FIXED:** Canned notices and the wrapper use `[% borrower.borrowernumber %]`.
- **FIXED:** A queue letter whose `----` split glued `patron: sms:` is repaired, and the CSV `messageText` is the quoted SMS or phone sentence from that letter. A CirriusImpact letter is not replaced with a generated fallback sentence.
- **ADDED:** Configure shows CHECKOUT, CHECKIN, and RENEWAL templates that can be copied into Koha’s Notices tool.
- **DOCS:** RELEASE_NOTES_v1.3.8, INSTALL, QUICKSTART, README, BYWATER_SUPPORTED_NOTICES.

## 1.3.7 - 2026-10-06

### Production claim endpoint
- **CHANGED:** Default **Bootstrap API URL** is now the production Configuration Portal, `https://configportal.cgsis.com/koha-bootstrap/v1/claim` (was the devel portal). Claim works on every CirriusImpact server behind that name; install tokens are valid on any of them.
- **UNCHANGED:** Sites that already saved a Bootstrap API URL keep it; branch sync uses the saved URL.
- **DOCS:** RELEASE_NOTES_v1.3.7, INSTALL, QUICKSTART, README.

## 1.3.6 - 2026-10-05

### Notice dates follow Koha's dateformat
- **FIXED:** Dates in SMS/voice text had day and month swapped when the day was 12 or less (e.g. HOLDDGST "Pickup by 7/10/2026" for 7 October); the export-time US rewrite of message text is removed.
- **CHANGED:** `{{ ci.due }}` and plugin fallback text use Koha's `dateformat` preference (`us`, `metric`, `dmydot`, `iso`), the same as `$KohaDates`, so all notices on a site use one format.
- **ADDED:** Voice scripts speak dates with the month name in the notice language ("October 7" / "7 October", "7 de octubre", "7 octobre"); the year is added only when it is not the current year.
- **UNCHANGED:** Export `date` column stays `DD/MM/YYYY`.
- **DOCS:** RELEASE_NOTES_v1.3.6, TEMPLATE_I18N, BYWATER_SUPPORTED_NOTICES, NOTIFICATION_TYPES, QUICKSTART, README.

## 1.3.5 - 2026-09-30

### Multi-item notices (incremental vs all-at-once)
- **CHANGED:** CHECKOUT, CHECKIN, RENEWAL and HOLDDGST templates use Koha's incremental `----` header/body/footer layout: each event appends one id (`checkouts:` / `old_checkouts:` / `holds:`), and the plugin renders all items into one SMS/call via `{{ ci.titles }}`, `{{ ci.titles_comma }}`, `{{ ci.due }}`.
- **CHANGED:** PREDUEDGST, DUEDGST, AUTO_RENEWALS_DGST and ODUE/ODUE2/ODUE3 templates loop over Koha's `checkouts` / `overdues` objects (titles and due dates for every item).
- **CHANGED:** Multi-item notices export one CSV row with `; `-joined `itemsID` / `title`.
- **ADDED:** Plugin upgrade rewrites untouched canned CirriusImpact templates (all versions since v1.1.43, all languages, `CODE-CI` and branch rows); locally edited rows are left alone and listed on Configure. CLI `install_message_templates.pl --upgrade [--dry-run]`.
- **ADDED:** DUEDGST SMS/voice templates; `DUE` / `DUEDGST` notices are exported.
- **FIXED:** ODUE/ODUE2/ODUE3 (and `-CI` variants) exported even without matching `overduerules`.
- **FIXED:** AUTO_RENEWALS_DGST template used a nonexistent `auto_renewals` object.
- **FIXED:** `CirriusImpact_TEST_MODE` looped forever on pending messages.
- **DOCS:** RELEASE_NOTES_v1.3.5, TEMPLATE_I18N, BYWATER_SUPPORTED_NOTICES, NOTIFICATION_TYPES, INSTALL, QUICKSTART.

## 1.3.4 - 2026-09-17

### Defaults wrap existing notices + Remove/revert
- **CHANGED:** Defaults and Consortia install modes **wrap** existing Koha `letter` text in CirriusImpact YAML (preserve library wording) instead of replacing with canned samples; archive original as `[%# Original Notice Template %]` comments.
- **ADDED:** Configure **Remove / revert templates** and CLI `--remove` (restore wrapped originals; delete canned `CODE-CI` samples).
- **DOCS:** INSTALL / QUICKSTART / RELEASE_NOTES_v1.3.4 updated.

## 1.3.3 - 2026-09-17

### Defaults wrap (interim)
- Wrap-existing Defaults/Consortia behavior; superseded the same day by **1.3.4** (adds remove/revert).

## 1.3.2 - 2026-08-03

### Install notice templates from Configure UI
- **ADDED:** Configure → **Install notice templates** runs the same installer as `install_message_templates.pl` (modes, services, languages, confirm overwrite).
- **ADDED:** `Koha::Plugin::Com::CirriusImpact::InstallMessageTemplates` shared module used by Configure and the CLI script.

## 1.3.1 - 2026-07-24

### Template installer modes + CODE-CI letter support
- **ADDED:** Install modes for `install_message_templates.pl`: `--defaults` (stock CODE at `branchcode=''`), `--ci-templates` (`CODE-CI` only; leave stock alone), `--consortia-branch=CODE` (branch-scoped same CODE), `--consortia-from-plugin` (from Configure → Branches / `enabled_branches`).
- **ADDED:** Plugin recognizes `*-CI` letter codes (`CHECKOUT-CI`, `HOLD-CI`, …) for export filters, mapping, HOLDDGST digests, and identifier backfill.
- **ENHANCED:** English SMS/phone stock wording in the installer (grammar and phrasing).
- **DOCS:** INSTALL / QUICKSTART / TEMPLATE_I18N updated for Claim + Branch services configure UI and installer modes (`--defaults` / `--ci-templates` / `--consortia-*`).

## 1.2.4 - 2026-07-20

### Multilingual notice templates (default / es-ES / fr-CA)
- **ADDED:** `install_message_templates.pl` installs English (`default`), Spanish (`es-ES`), and French (`fr-CA`) CirriusImpact YAML notices; `--languages` and `--no-restart` CLI options.
- **ADDED:** SMS bodies for spa/fre use GSM-7-safe ASCII so segments stay ~160 characters (accents would force UCS-2 ~70).
- **ADDED:** `_ci_normalize_language()` maps Koha IETF tags (`es-ES`, `fr-CA`, `default`) to CirriusImpact CSV `language` values `spa` / `fre` / `eng`.
- **ADDED:** `TEMPLATE_I18N.md` operator guide (ILS-neutral Notification Processor terminology).

## 1.2.3 - 2026-07-07

### HOLD CSV: wrong overdue messageText when Koha stores single-line YAML
- **FIXED:** Single-line `message_queue.content` (invalid YAML) no longer drops `sms.text` / `call.script`; content is normalized before `YAML::XS::Load`, with regex recovery and logging on failure.
- **FIXED:** Emergency SMS fallback is now **letter-code aware** (HOLD vs ODUE/DUE vs PREDUE, etc.); overdue wording is no longer applied to HOLD notices.
- **ADDED:** Phone (`call.script`) fallback when script is blank after parse; tries Koha `letter` table template before generated fallback text.

## 1.2.2 - 2026-06-12

### notification_mapping: DUE and DUEDGST
- **ADDED:** `DUE` and `DUEDGST` letter codes map to CirriusImpact notification type **1**, level **4**.
- **FIXED:** Overdue exports using letter code `DUE` no longer leave `notificationType` blank (CirriusImpact CSV validation rejection).

### PREDUE CSV: correct itemsID/title per notice row
- **FIXED**: Single PREDUE exports repeated the patron's earliest-due `itemsID` and `title` on every CSV row while `messageText` was correct per item (multi-item PREDUE class).
- **ENHANCED**: `_ci_backfill_predue_identifiers()` now extracts the title from rendered SMS/phone text (`due soon:`, `will be due soon:`, `is due`, etc.) and matches it to the patron's upcoming due items (same approach as CHECKOUT/ODUE).
- **ENHANCED**: Fallback uses `yaml_doc_index` when text extraction does not match.
- **FIXED**: `has_all` early exit now uses `next` per transport section instead of `return` from the whole backfill routine.

## 1.1.45 - 2026-05-26

### Notification Status Lifecycle + REST API
- **NEW**: Status now transitions through `pending` → `transmitted` → (`sent` | `pending` | `failed`).
  - When the plugin packages a notice into the outbound CSV and SFTPs it to the CirriusImpact service, the corresponding `message_queue` row is marked `transmitted` (was `sent`).
  - The remote CirriusImpact service is expected to call back into Koha to flip the status to `sent`, `pending`, or `failed` once the final delivery outcome is known.
- **NEW**: Extended `message_queue.status` ENUM to include `'transmitted'`. The plugin's `install` and `upgrade` hooks now run an idempotent `ALTER TABLE` that preserves existing ENUM values (no-op when `'transmitted'` is already present).
- **NEW**: REST API mounted at `/api/v1/contrib/cirriusimpact/`, modeled on ByWaterSolutions' MessageBee plugin:
  - `POST /message/{message_id}/status?status=sent|pending|failed[&failure_code=...][&subject=...][&content=...]`
  - `POST /message/{message_id}/content?content=...[&subject=...]`
  - Returns `204` on success, `400` on bad input, `404` when the message id is unknown, `500` on store errors.
- **NEW**: `Koha::Plugin::Com::CirriusImpact::API` controller and `openapi.json` shipped in the plugin bundle. The previously-empty `API.pm` stub is now a real Mojolicious controller; the duplicate stub at `Koha/Plugin/Com/CirriusImpact/CirriusImpact/API.pm` was removed.
- **ENHANCED**: Main plugin re-enables `api_routes()` and `api_namespace()` (namespace = `cirriusimpact`).

## 1.1.44 - 2026-05-26

### Expanded Notification Type Processing
- **FIXED**: `before_send_messages` previously only processed messages whose `letter_code` was an ODUE, HOLD, or PREDUE variant. Other notification types that already had installed message templates and notification mappings (CHECKOUT, CHECKIN, RENEWAL, AUTO_RENEWALS, AUTO_RENEWALS_DGST, MEMBERSHIP_EXPIRY, MEMBERSHIP_RENEWED, WELCOME, HOLD_SLIP) were silently dropped at the search filter and never reached the CirriusImpact pipeline.
- **ADDED**: New code-list helpers `_circulation_codes()` (CHECKOUT, CHECKIN), `_renewal_codes()` (RENEWAL, AUTO_RENEWALS, AUTO_RENEWALS_DGST), and `_membership_codes()` (MEMBERSHIP_EXPIRY, MEMBERSHIP_RENEWED, WELCOME).
- **ADDED**: `HOLD_SLIP` to `_hold_codes()` so hold-slip emails are picked up by the pipeline.
- **ENHANCED**: `before_send_messages` search filter now includes the new code groups in its `-or` clause so every type with an installed template flows through.
- **ENHANCED**: `_ci_backfill_additional_identifiers()` now backfills `HOLD_SLIP` (treated like HOLD), `AUTO_RENEWALS` (single item, like RENEWAL), and `AUTO_RENEWALS_DGST` (digest, multi-item with `title_list`/`itemsID_list`/`date_list`).

## 1.1.42 - 2026-02-18
- Describe the changes for 1.1.42 here.

## 1.1.41 - 2026-01-06
- Describe the changes for 1.1.41 here.

## 1.1.40 - 2026-01-06
- Describe the changes for 1.1.40 here.

## 1.1.39 - 2026-01-06
- Describe the changes for 1.1.39 here.

## 1.1.38 - 2025-11-12

### HOLDDGST Digest Title Deduplication and Message Text Fix
- **FIXED**: Titles were appearing duplicated in both the `title` field and `messageText` for HOLDDGST digest messages.
- **FIXED**: Item count was incorrect (showing 3 instead of 2) due to duplicate processing.
- **ENHANCED**: Improved digest grouping logic to properly extract titles from `title_list` with deduplication.
- **ENHANCED**: Single-message HOLDDGST cases now properly update `title` and `messageText` when multiple items are present.
- **ENHANCED**: Added proper handling of `itemsID_list` to ensure correct `itemsID` field in CSV.
- **DETAILS**: Refactored title/date extraction into a helper function that properly handles `title_list` arrays and dedupes entries.
- **TESTING**: Verified with SMS digest containing 2 holds that titles and messageText show correctly without duplication.

## 1.1.37 - 2025-11-11

### HOLDDGST Multi-Item Support
- **FIXED**: Voice digest (`HOLDDGST`) exports now include every waiting hold for the patron.
- **ENHANCED**: `itemsID`, `title`, and `date` columns list all items/dates using `; ` separators when more than one hold is present.
- **DETAILS**: Updated `_ci_backfill_additional_identifiers()` to fetch all waiting holds (removed `LIMIT 1`) and aggregate values for CSV output.
- **TESTING**: Verified with a patron having two waiting holds that both appear in the generated CSV.

## 1.1.25 - 2025-10-15

### Configurable Notification Type/Level Mapping System
- **NEW**: Added configurable YAML mapping file (`notification_mapping.yml`) for notification types and levels
- **NEW**: `_get_notification_type_and_level()` function with configurable mapping support
- **NEW**: Automatic CSV integration for `notificationType` and `notificationLevel` fields
- **NEW**: `kohaNotificationType` field (position 26) containing Koha letter codes
- **ENHANCED**: CSV field reordering to match exact specification:
  - `notificationType` (position 3): Mapping notification type (1-6)
  - `notificationLevel` (position 4): Mapping notification level (1-6)
  - `NotificationTypeID` (position 18): Empty field
  - `kohaNotificationType` (position 26): Koha letter code (HOLD, ODUE2, etc.)
- **FEATURES**: 
  - 21 supported message types with configurable Type/Level mapping
  - Fallback to hardcoded defaults if YAML file missing/corrupted
  - Cached loading for performance
  - No restart required for mapping changes
- **DOCUMENTATION**: Added `NOTIFICATION_TYPES.md` with complete usage guide
- **TESTING**: Verified configurable mapping system and CSV export integration

## 1.1.16 - 2025-10-14

### Critical Module Assignment Fix
- **FIXED**: HOLD templates now correctly assigned to 'reserves' module instead of 'circulation' module
- **ROOT CAUSE**: Phone messages were not being generated due to incorrect module assignments
- **SOLUTION**: Updated install_message_templates.pl to use correct module assignments:
  - HOLD* templates → 'reserves' module
  - ODUE* templates → 'circulation' module (unchanged)
  - PREDUE* templates → 'circulation' module (unchanged)
- **ADDED**: Missing HOLDPLACED and HOLDPLACED_PATRON templates
- **ENHANCED**: Direct database connection fallback for installer script
- **TESTED**: Verified phone messaging now works correctly for patron 51

### Template Coverage Improvements
- **ADDED**: HOLDPLACED_SMS and HOLDPLACED_PHONE templates
- **ADDED**: HOLDPLACED_PATRON_SMS and HOLDPLACED_PATRON_PHONE templates
- **ADDED**: HOLD_SLIP_EMAIL template in circulation module
- **COMPLETE**: All default Koha message types now have CirriusImpact templates

## 1.1.15 - 2025-10-13

### Message Template Installer
- **NEW**: Added `install_message_templates.pl` script for automatic template installation
- **30+ Templates**: Installs pre-configured templates for all supported message types
- **Complete Coverage**: Includes HOLD, CHECKOUT, CHECKIN, ODUE, PREDUE, and membership templates
- **SMS & Phone**: All templates include both SMS and Phone transport versions
- **CirriusImpact Ready**: All templates include proper YAML markers and CirriusImpact integration
- **Easy Installation**: Single command installs all templates: `sudo perl install_message_templates.pl`
- **Update Support**: Script updates existing templates or installs new ones as needed

### MessageText Configuration Option
- **NEW**: Added configuration checkbox to enable/disable messageText column in CSV output
- **Flexible Output**: Users can choose whether to include full message content in CSV files
- **Configuration UI**: Added "Include messageText column in CSV output" checkbox in plugin configuration
- **Conditional Processing**: CSV generation now checks configuration before including messageText column
- **Backward Compatible**: Default behavior maintains current functionality

## 1.1.14 - 2025-10-13

### Documentation Updates
- **NEW**: Updated README.md with digest grouping feature description
- **NEW**: Added comprehensive HOLDDGST digest grouping examples to QUICKSTART.md
- **NEW**: Added detailed digest grouping section to NOTICE_EXAMPLES.md
- **Enhanced**: Updated table of contents and cross-references
- **Complete**: All documentation now reflects current functionality including STAB_userSaluation population

## 1.1.13 - 2025-10-13

### HOLDDGST Digest Grouping
- **NEW**: Automatic grouping of multiple individual HOLDDGST messages into single digest messages
- **Smart Grouping**: Messages grouped by patron ID and transport type (SMS, Phone, Email)
- **Combined Titles**: Multiple item titles combined with semicolons (e.g., "The poems; Learning SQL")
- **Updated Message Text**: Message content automatically updated to show digest format
  - SMS: "CPL: You have 2 holds ready for pickup: Title 1; Title 2. Pickup by 10/20/2025."
  - Phone: "Hello Terry. Centerville. You have 2 holds ready for pickup: Title 1; Title 2. Pickup by 10/20/2025. Call 555-0100."
- **Patron Salutation**: STAB_userSaluation field populated based on patron gender (Mr./Ms.) when title field is empty
- **Implementation**: Digest grouping logic in `_generate_csv_output()` function with comprehensive logging

### Account and Hold Message Support
- **NEW**: Added backfill support for 7 additional message types: ACCOUNT_CREDIT, ACCOUNT_DEBIT, ACCOUNT_PAYMENT, ACCOUNT_WRITEOFF, ACCOUNTS_SUMMARY, HOLDPLACED, HOLDPLACED_PATRON
- **Database Integration**: Enhanced `_ci_backfill_additional_identifiers()` to query accountlines and reserves tables
- **Account Messages**: Queries `accountlines` table for transaction data, amounts, descriptions, and balances
- **Hold Messages**: Queries `reserves` table for hold placement information and expiration dates
- **Automatic Population**: All new message types automatically populate `itemsID`, `biblionumber`, `title`, and `date` fields
- **Coverage**: Backfill applies to all transport types (SMS, Phone, Email, WhatsApp)

### Template Examples Added
- **Documentation**: Added comprehensive templates for all 7 new message types in QUICKSTART.md and NOTICE_EXAMPLES.md
- **Phone Support**: Added phone templates for all new message types with proper greeting and call-to-action
- **Copy-Paste Ready**: All templates include proper YAML markers and variable usage
- **Expected Output**: Added detailed examples showing exactly what messages will look like
- **Template Variables**: Added support for account-specific variables (amount, description, balance, transaction_count)

### Implementation Details
- **Location**: Enhanced function at line 2075 in `CirriusImpact.pm`
- **Integration**: Called after each transport section is created (lines 498, 561, 664, 709, 746)
- **SQL Queries**: 
  - Account: `SELECT al.accountlines_id, al.amount, al.description FROM accountlines al...`
  - Summary: `SELECT SUM(al.amountoutstanding), COUNT(al.accountlines_id) FROM accountlines al...`
  - Hold: `SELECT r.reserve_id, r.biblionumber, b.title FROM reserves r JOIN biblio b...`
- **Error Handling**: Robust error handling and logging for all new message types
- **Debug Logging**: Comprehensive logging for troubleshooting

### Complete Message Type Coverage
- **Total Support**: Plugin now supports 20 different message types
- **Core Circulation**: HOLD, CHECKOUT, CHECKIN, ODUE, PREDUE (with digest variants)
- **Additional Types**: HOLD_CHANGED, HOLD_REMINDER, MEMBERSHIP_EXPIRY, MEMBERSHIP_RENEWED, RENEWAL, WELCOME
- **Account & Hold**: ACCOUNT_CREDIT, ACCOUNT_DEBIT, ACCOUNT_PAYMENT, ACCOUNT_WRITEOFF, ACCOUNTS_SUMMARY, HOLDPLACED, HOLDPLACED_PATRON
- **Production Ready**: All message types have automatic data population and comprehensive documentation

## 1.1.12 - 2025-10-13

### PREDUE Message Support
- **NEW**: Added `_ci_backfill_predue_identifiers()` function for PREDUE and PREDUEDGST notices
- **FIXED**: PREDUE messages now populate `itemsID`, `biblionumber`, `title`, and `date` fields
- **Query**: Uses direct SQL to fetch upcoming due items from `issues` table
- **Digest Support**: Handles both single PREDUE and digest PREDUEDGST message types
- **Message Correction**: Automatically fixes empty template variables in message text
- **Multi-Item Display**: For digest messages, shows all items in message text even if CSV shows first item
- **Coverage**: Backfill applies to all transport types (SMS, Phone, Email, WhatsApp)

### Template Examples Added
- **Documentation**: Added complete PREDUE templates to QUICKSTART.md and NOTICE_EXAMPLES.md
- **Copy-Paste Ready**: All templates include proper YAML markers and variable usage
- **Digest Logic**: Templates handle both single items and multiple items with proper conditional logic
- **Fallback Support**: Simple templates work even when Koha template variables are empty

### Implementation Details
- **Location**: New function at line 1912 in `CirriusImpact.pm`
- **Integration**: Called after each transport section is created (lines 497, 559, 661, 705, 741)
- **SQL Query**: `SELECT i.itemnumber, it.biblionumber, b.title, i.date_due FROM issues i...`
- **Message Text Fix**: Regex replacement for empty variables in digest messages
- **Debug Logging**: Comprehensive logging for troubleshooting

### Testing Status
- ✅ PREDUE messages: Working perfectly with automatic backfill
- ✅ PREDUEDGST messages: Working perfectly with all items in message text
- ✅ CSV fields: All populated correctly (itemsID, title, date, biblionumber)
- ✅ Message text: Automatically corrected to show all items for digest messages

## 1.1.9 - 2025-10-12

### CHECKIN Message Support
- **NEW**: Added `_ci_backfill_checkin_identifiers()` function for CHECKIN notices
- **FIXED**: CHECKIN messages now populate `itemsID`, `biblionumber`, `title`, and `date` (returndate)
- **Query**: Uses direct SQL to fetch recent check-in data from `old_issues` table (last 24 hours)
- **Title Matching**: Extracts title from rendered script/text and matches to database check-in
- **Fallback**: Uses `yaml_doc_index` for item distribution when title matching fails
- **Coverage**: Backfill applies to all transport types (SMS, Phone, Email, WhatsApp)

### ODUE Template Simplification
- **FIXED**: ODUE templates simplified to avoid `overdues.size` method calls
- **Workaround**: Addresses Koha Template Toolkit issue with `.size` on Koha::Objects collections
- **Format**: Single-item format (one message per overdue item)
- **Documentation**: Updated QUICKSTART.md and NOTICE_EXAMPLES.md with working templates
- **Behavior**: ODUE generates individual messages per overdue item (not digest)
- **Suppression**: Phone ODUE messages correctly suppressed when patron has SMS enabled

### Implementation Details
- **Location**: New function at line 1472 in `CirriusImpact.pm`
- **Integration**: Called after each transport section is created (lines 496, 557, 658, 701, 736)
- **Title Extraction**: Regex pattern `/checked in:\s+(.+?)\.\s+Thank you/i`
- **Data Source**: `old_issues` table (WHERE `returndate >= DATE_SUB(NOW(), INTERVAL 1 DAY)`)

### Testing Status
- ✅ HOLD messages: Working perfectly
- ✅ CHECKOUT messages: Working perfectly
- ✅ CHECKIN messages: Working perfectly
- ✅ ODUE messages: Working perfectly (simplified format)
- ✅ ODUE suppression: Phone messages correctly suppressed when SMS enabled

## 1.1.8 - 2025-10-12

### Critical Bug Fixes (Multi-Document YAML Support)
- **FIXED**: Koha's invalid YAML separator `------` now converted to valid `---` before parsing
- **FIXED**: Multi-document YAML from concatenated notices now parses correctly
- **FIXED**: Phone CHECKOUT messages now populate all fields (itemsID, title, date, messageText)
- **FIXED**: Title matching extracts title from script and matches to correct checkout in database
- **Enhancement**: Each YAML document tracked separately with `yaml_doc_index` for accurate item distribution
- **Enhancement**: Intelligent title extraction and matching prevents misaligned CSV columns

### CSV Export Improvements
- **FIXED**: messageText column now populated correctly for phone messages (call:script content)
- **FIXED**: itemsID, title, and messageText columns now perfectly aligned for all CHECKOUT messages
- **Enhancement**: Title extracted from rendered template script and matched to database checkout
- **Reliability**: All CSV columns consistent across multiple checkout messages

### Testing Results
- ✅ HOLD messages: Working perfectly (4 holds tested)
- ✅ CHECKOUT messages: Working perfectly (3 checkouts tested)
- ✅ CSV columns aligned: itemsID, title, messageText all match
- ✅ Multi-document YAML: Properly parsed and processed
- ✅ Phone scripts: Correctly populated in messageText column

## 1.1.7 - 2025-10-11

### SMS::Send Driver Integration
- **NEW**: Created SMS::Send::US::CirriusImpact driver for Koha integration
- **Driver Location**: `/usr/share/perl5/SMS/Send/US/CirriusImpact.pm`
- **Regional Support**: Accepts phone numbers with or without + prefix (US regional and international)
- **Installation Scripts**: Added automated `install_sms_driver.pl` and `update_and_test.sh`
- **Verification**: Added `verify_installation.pl` to check complete installation

### Critical Bug Fixes
- **FIXED**: $self object interpolation bug causing `HASH(0x...)` to appear in text fields
- **FIXED**: `_ci_insert_title_into_text()` now handles both method and function call styles
- **FIXED**: Phone messages not getting backfilled with item data
- **FIXED**: Regional phone number validation error

### CHECKOUT Message Enhancements
- **NEW**: `_ci_backfill_checkout_identifiers()` function
- **Enhancement**: CHECKOUT messages now populate itemsID, biblionumber, title, and date automatically
- **Query**: Uses direct SQL to fetch active checkout data from issues table
- **Distribution**: Uses message_id to distribute titles across multiple checkouts

### Backfill Improvements
- **Enhancement**: Both `_ci_backfill_odue_identifiers()` and `_ci_backfill_checkout_identifiers()` now check ALL transport sections (call, sms, email, whatsapp)
- **Fix**: Backfill now runs AFTER each transport section is created (lines 633, 675, 709)
- **Reliability**: No longer relies on database transport type, checks actual section existence
- **Coverage**: Works for phone/voice, SMS, email, and WhatsApp messages

### Documentation
- **NEW**: NOTICE_EXAMPLES.md - 30+ complete notice template examples
- **NEW**: DIGEST_QUICK_REFERENCE.md - Quick reference for digest notices
- **NEW**: TESTING.md - Comprehensive testing guide
- **NEW**: INTERNATIONAL_SUPPORT.md - International phone number documentation
- **NEW**: FIXES_APPLIED.md - Complete list of all fixes
- **NEW**: INSTALL.md - Detailed installation guide
- **NEW**: QUICKSTART.md - 5-minute setup guide
- **Updated**: All documentation to use `US::CirriusImpact` driver

### Notice Template Examples
- **10 CHECKOUT digest options**: Single item, all items, formatted lists, numbered, multi-transport
- **10 HOLD digest options**: With expirations, pickup locations, compact formats
- **10 ODUE digest options**: With fine amounts, days overdue, severity grouping, escalating urgency
- **Syntax Guide**: Complete Template Toolkit reference for loops and variables

### Testing & Verification
- **NEW**: Automated update and test script (`update_and_test.sh`)
- **NEW**: Complete testing procedures (TESTING.md)
- **NEW**: Final test instructions (TEST_NOW.txt)
- **Enhancement**: Color-coded output for all scripts (✓ success, ✗ error, ⚠ warning, ℹ info)

### Driver Changes
- **Change**: Moved from `SMS::Send::CirriusImpact` to `SMS::Send::US::CirriusImpact`
- **Reason**: US regional driver allows phone numbers without + prefix while still accepting international numbers
- **Compatibility**: Works with US regional (555-0100) AND international (+44 20 1234 5678) formats
- **Version**: Driver v1.0.1

### Configuration
- **Update Required**: SMSSendDriver preference must be set to 'US::CirriusImpact' (changed from 'CirriusImpact')
- **Documentation**: All guides updated with correct driver name

### Package Contents
- **Total Files**: 22 (increased from 11)
- **Documentation**: 9 markdown files (75KB)
- **Scripts**: 3 executable scripts (install, verify, update)
- **Examples**: 30+ notice templates
- **Package Size**: ~150KB total

### Known Issues
- **SMTP Error**: Non-CirriusImpact email messages may show SMTP connection error (Koha configuration issue, not plugin bug)
- **Workaround**: Configure SMTP with `koha-email-enable` or ensure all email notices have `CirriusImpact: yes` header

---

## 1.1.6 - 2025-10-11
- **Installation Fix**: Archive directory is now automatically created on first run if it doesn't exist
- **Error Handling**: Fixed "Can't open log file (No such file or directory)" error on fresh installations
- **Directory Creation**: Archive directory is created with proper permissions (0755) before Log4perl initialization

## 1.1.5 - 2025-10-11
- **MAJOR UPDATE**: Complete CSV output implementation with all 25 required fields
- **CSV Format**: Changed output format from JSON to CSV for CirriusImpact integration
- **Multi-Transport Support**: Full support for SMS, Phone/Voice, Email, and WhatsApp message types
- **ODUE Suppression**: Implemented cross-message suppression - phone messages are automatically suppressed when SMS exists for the same patron and ODUE notice
- **Title Resolution**: Fixed title field to show correct book titles for different ODUE messages (ODUE, ODUE2, ODUE3)
- **Phone Number Handling**: Fixed phone number population for all transport types (phone, SMS)
- **Letter Code Display**: Changed `notificationType` field to display letter codes (HOLD, ODUE, ODUE2, ODUE3) instead of transport types
- **Print Transport Handling**: Added logic to skip print transport messages in CSV output
- **Database Queries**: Implemented direct SQL queries for overdue items to ensure reliable data retrieval
- **Data Structure Fixes**: Corrected data extraction to properly navigate message_type structures
- **Debug Output**: Added comprehensive logging for troubleshooting (phone, email, SMS, WhatsApp sections)
- **Configuration**: Fixed configuration mapping for `skip_odue_if_other_if_sms_or_email` setting
- **Error Handling**: Fixed uninitialized value warnings in debug output
- **CSV Fields**: All 25 fields properly populated: commType, language, notificationType, notificationLevel, patronBarCode, STAB_userSalutation, patronFirstName, patronLastName, phone, email, branch, branchname, itemsID, date, title, DeliveryOptionID, LanguageID, NotificationTypeID, ReportingOrgID, PatronID, ItemRecordID, RequestID, PickupAreaDescription, TxnID, AccountBalance

## 1.1.4
- Fix: declare SMS/WhatsApp variables under strict; WhatsApp exports as its own section; add `whatsapp` to default section order; clean $VERSION.
- Added YAML sample for Email notice (commType E).
- Added YAML sample for WhatsApp notice (treated as SMS with commType W).
- Remove JSON example from configuration page.
- Replace with updated YAML samples for Phone (call) and SMS showing all available fields (no copy buttons).
- Place the additional mapping fields directly inside the active transport section (`call` for phone, `sms` for SMS) so they appear in the output without changing `section_order`.
- Keep blanks for missing values. `commType` = V (phone), E (email), S (sms).
- Add `export_fields` block to JSON export including requested static mappings.
- Map commType to V/E/S based on transport (phone/email/sms).
- FIX: honor nested `sms:`/`call:` keys (`text`, `reference`, `to_numbers`) and flat keys.
- Preserve unresolved TT tokens literally.
- Keep `sms`/`call` sections when enabled/transport/hints exist.
- Add `sms`/`call` sections unconditionally based on enable/transport/YAML hints.
- Add Copy buttons to configuration samples.
- Safe HTML-escaped TT placeholders in sample YAML (avoids 500 errors).
- Fix Error 500 by HTML-escaping TT placeholders in sample YAMLs.
- Add Overdue (SMS/Phone) samples to configuration.
- Keep Enable Phone/SMS toggles and section-order control.
