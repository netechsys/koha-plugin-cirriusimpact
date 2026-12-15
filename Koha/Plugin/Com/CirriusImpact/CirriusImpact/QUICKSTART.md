# CirriusImpact Plugin - Quick Start Guide

## Overview

**International Support:** This plugin works with phone numbers in any format - US (+1), UK (+44), Australia (+61), or regional formats. The SMS::Send driver accepts international and local number formats.

Download the latest released KPZ from [GitLab Releases](https://smsgit2.cgsis.com/tcr/koha-plugin-cirriusimpact/-/releases) (or from CirriusImpact directly). Current stable: **v1.3.16**.

## Installation (10 minutes)

### Step 1: Upload Plugin to Koha

1. Download `koha-plugin-cirriusimpact-v{VERSION}.kpz` from [GitLab Releases](https://smsgit2.cgsis.com/tcr/koha-plugin-cirriusimpact/-/releases)
2. Go to **More > Administration > Plugins > Upload Plugin**
3. Select the KPZ file (e.g. `koha-plugin-cirriusimpact-v1.3.16.kpz`)
4. Click **Upload** and wait for installation to complete

**Note:** The SMS::Send drivers are **automatically included** in the KPZ and extracted during installation — **no manual installation required.**

Drivers land under:
- `/var/lib/koha/{instance}/plugins/SMS/Send/CirriusImpact.pm` (international)
- `/var/lib/koha/{instance}/plugins/SMS/Send/US/CirriusImpact.pm` (regional + international)

### Step 2: Configure Koha System Preference

**More > Administration → System preferences → Patrons** (search for SMS):

| Preference | Value |
|------------|-------|
| **SMSSendDriver** | `US::CirriusImpact` (recommended; regional + international) |
| **SMSSendUsername** | leave blank (plugin) |
| **SMSSendPassword** | leave blank (plugin) |

Alternative (international only): `CirriusImpact` — requires a `+` prefix on all phone numbers.

### Step 3: Verify Installation

```bash
sudo koha-shell INSTANCE -c \
  'cd /var/lib/koha/INSTANCE/plugins/Koha/Plugin/Com/CirriusImpact/CirriusImpact && perl verify_installation.pl'
```

**Expected output:**
```
✓ SMS::Send::US::CirriusImpact driver is installed (current)
✓ SMS::Send::CirriusImpact driver is installed (legacy)
✓ All required Perl modules found
✓ All plugin files present
✓ All checks passed!
```

**Common warning (normal):** Archive directory not found → created automatically on first export.

### Step 4: Configure Plugin (Claim + Branch services)

1. Go to **More > Administration > Plugins**
2. Find **CirriusImpact** → **Actions** → **Configure**

#### A. Claim configuration (preferred)

Use the one-time install token CirriusImpact gives you. Claim fills Connection (SFTP) and sets consortia mode.

| Field | What to enter |
|-------|----------------|
| **Bootstrap API URL** | Default `https://configportal.cgsis.com/koha-bootstrap/v1/claim`; change only if CirriusImpact gives you another URL |
| **Library ID** | Portal library name (standalone, Type 1 consortia, or Type 2 **root**) |
| **Install token** | One-time token from CirriusImpact |

Click **Claim / Re-claim**. After success, the SFTP connection is saved as a Koha file transport (the selected **SFTP server**, or a new one named **CirriusImpact**) and selected under **Connection**. Edit it in **Administration → File transports**.

**Type 2 members must not Claim** — only the root library claims on the shared Koha instance.

If CirriusImpact directs you not to use Claim, add an SFTP transport in **Administration → File transports** and select it as **SFTP server** on Configure.

#### B. Branch services (replaces old Enable SMS / Phone checkboxes)

Services are **per home branch** (opt-in). New branches default **off**.

**Standalone / Type 1 (Standard Consortia — `consortia_mode=shared`):**

| Column | Meaning |
|--------|---------|
| **SMS** | Export SMS notices for that branch |
| **CIXL** | Append Interactive Portal short URL to SMS (requires SMS on the same branch) |
| **Outbound** | Export voice/phone notices for that branch |

On **Save**, the matrix syncs to the Configuration Portal (requires a successful Claim first).

**Type 2 (Independent Consortia — `consortia_mode=independent`):**

1. **Member services** — SMS / CIXL / Outbound per Portal member (within entitlements; CIXL requires SMS)
2. **Branch → member** — assign each Koha branch to exactly one member

#### C. Features

| Option | Purpose |
|--------|---------|
| **Skip calling ODUE if patron has SMS or Email** | Suppress voice when SMS/email preference exists |
| **Include messageText column in CSV output** | On unless you uncheck it and Save. Puts the notice sentence in the CSV |

Click **Save**.

**Export behavior:** Notices for a home branch/service that is unchecked are **not exported**. Those SMS/phone queue rows are marked **failed** with a reason so Koha does not retry them as its own SMS. Enable the branch/service before expecting CirriusImpact delivery.

### Step 5: Install Message Templates (Recommended)

**Option A — from Configure (no SSH):** After saving Branch services, open **Configure → Install notice templates**. **CI templates** and **System default** are selected. Choose **Library Existing** to wrap current wording. Choose a **Consortia** destination to write that same choice onto branch letters. To undo later, use **Remove / revert templates** with the same choices. Results appear on the same page.

**Option B — CLI** (`koha-shell`), same options as the UI:

```bash
sudo koha-shell INSTANCE -c \
  'perl /var/lib/koha/INSTANCE/plugins/Koha/Plugin/Com/CirriusImpact/CirriusImpact/install_message_templates.pl --defaults --no-restart'
```

#### Install modes

Pick **what** to write and **where** it goes. Configure shows these as two choices. On the command line, `--ci-templates` is canned text at system default, and a consortia flag is wrap unless you add `--consortia-content=ci-templates`.

| Mode | What it does | When to use |
|------|----------------|-------------|
| `--defaults` | **Wrap** existing letters at `branchcode=''` | Single library (default if no mode given) |
| `--ci-templates` | **Canned** CI templates on the normal letter at `branchcode=''` | Replace the system-default SMS/phone notice with the CI default |
| `--consortia-branch=CPL[,UPL…]` | Same letter code on those Koha branchcodes. Wraps unless `--consortia-content=ci-templates` | Consortia; explicit Koha branchcodes |
| `--consortia-from-plugin` | Same for every branch with a service enabled in Configure → **Branch services** | Consortia after the matrix is saved |
| `--consortia-content=ci-templates` | With either consortia flag, write the canned CI templates on those branches instead of wrapping | Consortia that should use the CI default wording |

**Important:** `--consortia-branch=CPL` updates `CHECKOUT` with `branchcode=CPL`, **not** `CHECKOUT-CPL`. Use Koha branchcodes (`CPL`, `UPL`), not CirriusImpact library IDs (`KDEMO_CPL`).

Defaults/Consortia wrap your existing notice text and archive the original in `[%# Original Notice Template %]` comments. Add `--remove` (or Configure → Remove / revert) to restore.

#### Default behavior (no mode flags → `--defaults`)

- Wrap stock letter `CODE` at `branchcode=''`
- Services: SMS and phone
- Languages: `default`, `en`, `es-ES`, `fr-CA`
- Skip notices that already have `CirriusImpact: yes`
- A transport with no notice text yet gets the canned template, so SMS can be started without an existing SMS letter
- CHECKOUT, CHECKIN, RENEWAL and HOLDDGST are rebuilt so the `----` repeat stays outside the sentence
- `letter.name` is left unchanged and kept the same across transports

Templates cover HOLD, HOLDDGST, CHECKOUT, CHECKIN, ODUE/ODUE2/ODUE3, PREDUE/PREDUEDGST, HOLD_CHANGED, HOLD_REMINDER, RENEWAL, MEMBERSHIP_EXPIRY, MEMBERSHIP_RENEWED, WELCOME, and more.

#### Common install commands

**Single library:**

```bash
sudo koha-shell INSTANCE -c \
  'perl .../install_message_templates.pl --defaults --no-restart'
```

**Revert Defaults wrap:**

```bash
sudo koha-shell INSTANCE -c \
  'perl .../install_message_templates.pl --defaults --remove --no-restart'
```

**Consortia (branches from Branch services matrix):**

```bash
sudo koha-shell INSTANCE -c \
  'perl .../install_message_templates.pl --consortia-from-plugin --no-restart'
```

**Consortia (explicit branches):**

```bash
sudo koha-shell INSTANCE -c \
  'perl .../install_message_templates.pl --consortia-branch=CPL,UPL --no-restart'
```

**CI Defaults on the normal notices:**

```bash
sudo koha-shell INSTANCE -c \
  'perl .../install_message_templates.pl --ci-templates --no-restart'
```

**SMS only:**

```bash
sudo koha-shell INSTANCE -c \
  'perl .../install_message_templates.pl --services=sms --no-restart'
```

**Phone/voice only:**

```bash
sudo koha-shell INSTANCE -c \
  'perl .../install_message_templates.pl --services=phone --no-restart'
```

**Spanish-primary Default tab** (applies to canned CI-templates content for `letter.lang=default`):

```bash
sudo koha-shell INSTANCE -c \
  'perl .../install_message_templates.pl --default-language=spa --no-restart'
```

**SMS only, Spanish default, English + Spanish rows:**

```bash
sudo koha-shell INSTANCE -c \
  'perl .../install_message_templates.pl --services=sms --default-language=spa --languages=default,en,es-ES --no-restart'
```

#### Options reference

| Option | Values | Default |
|--------|--------|---------|
| `--defaults` | flag | used if no mode given |
| `--ci-templates` | flag | off |
| `--consortia-branch` | Koha branchcode(s), repeatable / comma-separated | none |
| `--consortia-from-plugin` | flag | off |
| `--consortia-content` | `existing` (wrap) or `ci-templates` (canned), with a consortia mode | `existing` |
| `--remove` | restore wrapped originals, restore or delete CI Defaults, and delete older `CODE-CI` rows | off |
| `--upgrade` | rewrite untouched canned CirriusImpact notices to the current multi-item shape (add `--dry-run` to preview) | off |
| `--services` | `sms`, `phone` (comma-separated) | `sms,phone` |
| `--default-language` | `en`/`eng`, `es-ES`/`spa`, `fr-CA`/`fre` | `en` |
| `--languages` | `default`, `en`, `es-ES`, `fr-CA` (comma-separated) | all four |
| `--no-restart` | skip interactive Koha restart prompt | off |

Aliases: `--transports` = `--services`; `text`→sms; `voice`/`call`→phone.

For multilingual notices, enable **TranslateNotices** and add `en` / `es-ES` / `fr-CA` to **OPACLanguages**. See `TEMPLATE_I18N.md` and `INSTALL.md`.

### Step 6: Configure Notice Templates (If Not Using Auto-Install)

**Important:** SMS, Phone, Email, and WhatsApp are **separate notice definitions** in Koha. Define each transport notification template for each notice type.

**Important:** The below are Cut and Paste examples for SMS and Phone transport types for Hold, Overdue, Check-in and Check-out notices.  Make sure to copy the entire notice definition including the --- above and below. (Copy everything between the '''yaml and ''')

#### HOLD Notice Examples

**SMS Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
hold: [% hold.reserve_id %]
sms:
  text: "[% branch.branchcode %]: [% IF holds.size > 1 %][% holds.size %] holds ready: [% FOREACH h IN holds %][% h.biblio.title %][% UNLESS loop.last %]; [% END %][% END %][% ELSE %]Hold ready: [% biblio.title %][% END %]. Pickup by [% holds.0.expirationdate || hold.expirationdate | $KohaDates %]"
---
```

**Phone Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
hold: [% hold.reserve_id %]
call:
  script: "Hello [% borrower.firstname %]. [% branch.branchname %]. [% IF holds.size > 1 %][% holds.size %] items ready: [% FOREACH h IN holds %][% h.biblio.title %][% UNLESS loop.last %], [% END %][% END %][% ELSE %]One item ready: [% biblio.title %][% END %]. Pickup by [% holds.0.expirationdate || hold.expirationdate | $KohaDates %]. Call 555-0100."
---
```

**Incremental vs all-at-once:** CHECKOUT, CHECKIN, RENEWAL and HOLDDGST are built incrementally by Koha (header / `----` body / `----` footer, one body per event); PREDUEDGST, DUEDGST, AUTO_RENEWALS_DGST and ODUE* are rendered all at once and must loop over `checkouts` / `overdues`. Checkout, check-in, and renewal fill `{{ ci.titles }}` (SMS) and `{{ ci.titles_comma }}` (voice). Digest sentences name two titles and then say how many more. The export is one CSV row with `; `-joined `itemsID` / `title`. See [RELEASE_NOTES_v1.3.14.md](RELEASE_NOTES_v1.3.14.md).

#### HOLDDGST (Hold Digest) Notice Examples

Koha builds HOLDDGST **incrementally**: each hold filled while the notice is pending appends the `----` body (one `- reserve_id`). The plugin sends one message that names two titles and then says how many more.

**SMS Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Ready for pickup: {{ ci.titles_2 }}{{ ci.more_en }}. Pickup by {{ ci.due }}."
holds:
----
  - [% hold.reserve_id %]
----
---
```

**Phone Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
call:
  script: "Hello [% borrower.firstname %]. This is [% branch.branchname %]. The following items are ready for pickup: {{ ci.titles_2_comma }}{{ ci.more_en }}. Pickup by {{ ci.due }}. Call [% branch.branchphone %]."
holds:
----
  - [% hold.reserve_id %]
----
---
```

#### CHECKOUT Notice Examples

Koha builds CHECKOUT **incrementally**: each checkout appends the body between the `----` lines. Nothing but the id line may go between the markers.

**SMS Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Checked out: {{ ci.titles }}. Due {{ ci.due }}."
checkouts:
----
  - [% checkout.issue_id %]
----
---
```

**Phone Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
call:
  script: "Hello [% borrower.firstname %]. This is [% branch.branchname %]. You checked out: {{ ci.titles_comma }}. Due {{ ci.due }}. Thank you!"
checkouts:
----
  - [% checkout.issue_id %]
----
---
```

#### CHECKIN (Item Returned) Notice Examples

Koha builds CHECKIN **incrementally** from `old_issues`, so the body uses `old_checkout.issue_id` under `old_checkouts:`.

**SMS Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Checked in: {{ ci.titles }}. Thank you!"
old_checkouts:
----
  - [% old_checkout.issue_id %]
----
---
```

**Phone Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
call:
  script: "Hello [% borrower.firstname %]. This is [% branch.branchname %]. The following items were checked in: {{ ci.titles_comma }}. Thank you!"
old_checkouts:
----
  - [% old_checkout.issue_id %]
----
---
```

#### RENEWAL (Item Renewed) Notice Examples

Koha builds RENEWAL **incrementally** (requires the **RenewalSendNotice** system preference).

**SMS Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Renewed: {{ ci.titles }}. New due date: {{ ci.due }}. Call [% branch.branchphone %]."
checkouts:
----
  - [% checkout.issue_id %]
----
---
```

**Phone Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
call:
  script: "Hello [% borrower.firstname %]. This is [% branch.branchname %]. The following items have been renewed: {{ ci.titles_comma }}. The new due date is {{ ci.due }}. Call [% branch.branchphone %]."
checkouts:
----
  - [% checkout.issue_id %]
----
---
```

#### PREDUEDGST (Due Soon Digest) Notice Examples

Koha renders PREDUEDGST **all at once** (`advance_notices.pl`) and passes every item as `checkouts`. The notice names two titles and their due dates, then says how many more.

**SMS Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
checkouts: "[% FOREACH c IN checkouts %][% c.issue_id %],[% END %]"
sms:
  text: "[% branch.branchcode %]: Reminder - due soon: [% FOREACH c IN checkouts %][% c.title | remove('[ /:;,.]+$') %] ([% c.date_due | $KohaDates %])[% UNLESS loop.last %]; [% END %][% END %]. Please return or renew. Call [% branch.branchphone %]."
---
```

**Phone Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
checkouts: "[% FOREACH c IN checkouts %][% c.issue_id %],[% END %]"
call:
  script: "Hello [% borrower.firstname %]. This is [% branch.branchname %]. This is a reminder that the following items are due soon: [% FOREACH c IN checkouts %][% c.title | remove('[ /:;,.]+$') %] ([% c.date_due | $KohaDates %])[% UNLESS loop.last %], [% END %][% END %]. Please return or renew. Call [% branch.branchphone %]."
---
```

#### DUEDGST (Due Today Digest) Notice Examples

Same as PREDUEDGST, for items due today.

**SMS Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
checkouts: "[% FOREACH c IN checkouts %][% c.issue_id %],[% END %]"
sms:
  text: "[% branch.branchcode %]: Due today: [% FOREACH c IN checkouts %][% c.title | remove('[ /:;,.]+$') %][% UNLESS loop.last %]; [% END %][% END %]. Please return or renew. Call [% branch.branchphone %]."
---
```

**Phone Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
checkouts: "[% FOREACH c IN checkouts %][% c.issue_id %],[% END %]"
call:
  script: "Hello [% borrower.firstname %]. This is [% branch.branchname %]. The following items are due today: [% FOREACH c IN checkouts %][% c.title | remove('[ /:;,.]+$') %][% UNLESS loop.last %], [% END %][% END %]. Please return or renew. Call [% branch.branchphone %]."
---
```

#### ODUE (Overdue) Notice Examples

Koha renders ODUE **all at once** (`overdue_notices.pl`) and passes the patron's overdue items as `overdues`. ODUE2 / ODUE3 use the same shape; verify **Tools > Overdue notice/status triggers** point to these letters.

**SMS Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
checkouts: "[% FOREACH o IN overdues %][% o.issue_id %],[% END %]"
sms:
  text: "[% branch.branchcode %]: Overdue: [% FOREACH o IN overdues %][% o.item.biblio.title | remove('[ /:;,.]+$') %] ([% o.date_due | $KohaDates %])[% UNLESS loop.last %]; [% END %][% END %]. Please return or renew. Call [% branch.branchphone %]."
---
```

**Phone Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
checkouts: "[% FOREACH o IN overdues %][% o.issue_id %],[% END %]"
call:
  script: "Hello [% borrower.firstname %]. This is [% branch.branchname %]. You have overdue items: [% FOREACH o IN overdues %][% o.item.biblio.title | remove('[ /:;,.]+$') %] ([% o.date_due | $KohaDates %])[% UNLESS loop.last %], [% END %][% END %]. Please return or renew at your earliest convenience. Call [% branch.branchphone %]."
---
```

#### AUTO_RENEWALS_DGST (Auto-renewal Digest) Notice Examples

Koha renders AUTO_RENEWALS_DGST **all at once** (`automatic_renewals.pl`). The notice lists items that were renewed, including a last renewal (`auto_renew_final` or `auto_unseen_final`). It names two titles, then says how many more.

**SMS Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
checkouts: "[% FOREACH c IN checkouts %][% IF !c.auto_renew_error || c.auto_renew_error == 'auto_renew_final' || c.auto_renew_error == 'auto_unseen_final' %][% IF idsep %],[% END %][% c.issue_id %][% idsep = 1 %][% END %][% END %]"
sms:
  text: "[% n = 0 %][% branch.branchcode %]: Auto-renewal: [% FOREACH c IN checkouts %][% IF !c.auto_renew_error || c.auto_renew_error == 'auto_renew_final' || c.auto_renew_error == 'auto_unseen_final' %][% IF n < 2 %][% IF n %]; [% END %][% c.item.biblio.title | remove('[ /:;,.]+$') %] ([% c.date_due | $KohaDates %])[% END %][% n = n + 1 %][% END %][% END %][% IF n > 2 %] and [% n - 2 %] more[% END %]. Call [% branch.branchphone %]."
---
```

**Phone Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
checkouts: "[% FOREACH c IN checkouts %][% IF !c.auto_renew_error || c.auto_renew_error == 'auto_renew_final' || c.auto_renew_error == 'auto_unseen_final' %][% IF idsep %],[% END %][% c.issue_id %][% idsep = 1 %][% END %][% END %]"
call:
  script: "[% n = 0 %]Hello [% borrower.firstname %]. This is [% branch.branchname %]. Auto-renewal update: [% FOREACH c IN checkouts %][% IF !c.auto_renew_error || c.auto_renew_error == 'auto_renew_final' || c.auto_renew_error == 'auto_unseen_final' %][% IF n < 2 %][% IF n %], [% END %][% c.item.biblio.title | remove('[ /:;,.]+$') %] ([% c.date_due | $KohaDates %])[% END %][% n = n + 1 %][% END %][% END %][% IF n > 2 %] and [% n - 2 %] more[% END %]. Call [% branch.branchphone %]."
---
```

#### PREDUE (Single Item) Notice Examples

**PREDUE (Single Item) - SMS Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: [% biblio.title %] is due [% issue.date_due | $KohaDates %]. Please return or renew."
---
```

**PREDUE (Single Item) - Phone Transport:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
call:
  script: "Hello [% borrower.firstname %]. [% branch.branchname %]. [% biblio.title %] is due [% issue.date_due | $KohaDates %]. Please return or renew. Call 555-0100."
---
```

**Note:** Use `advance_notices.pl` to generate PREDUE / PREDUEDGST / DUEDGST messages: `/usr/share/koha/bin/cronjobs/advance_notices.pl -c -v`

#### Additional Message Types

**HOLD_CHANGED (Hold Status Changed) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Your hold for [% biblio.title %] has changed status. Check your account for details."
---
```

**HOLD_CHANGED (Hold Status Changed) - Phone:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
call:
  script: "Hello [% borrower.firstname %]. [% branch.branchname %]. Your hold for [% biblio.title %] has changed status. Please check your account for details. Call 555-0100."
---
```

**HOLD_CHANGEDGST (Hold Status Changed - Digest) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: [% IF holds && holds.size > 1 %][% holds.size %] holds have changed status: [% FOREACH h IN holds %][% h.biblio.title %][% UNLESS loop.last %]; [% END %][% END %][% ELSE %]Your hold for [% biblio.title %] has changed status[% END %]. Check your account for details."
---
```

**HOLD_CHANGEDGST (Hold Status Changed - Digest) - Phone:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
call:
  script: "Hello [% borrower.firstname %]. [% branch.branchname %]. [% IF holds && holds.size > 1 %][% holds.size %] holds have changed status: [% FOREACH h IN holds %][% h.biblio.title %][% UNLESS loop.last %], [% END %][% END %][% ELSE %]Your hold for [% biblio.title %] has changed status[% END %]. Please check your account for details. Call 555-0100."
---
```

**HOLD_REMINDER (Hold Reminder) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Reminder: You have a hold for [% biblio.title %] ready for pickup. Expires [% hold.expirationdate | $KohaDates %]."
---
```

**HOLD_REMINDER (Hold Reminder) - Phone:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
call:
  script: "Hello [% borrower.firstname %]. [% branch.branchname %]. Reminder: You have a hold for [% biblio.title %] ready for pickup. Expires [% hold.expirationdate | $KohaDates %]. Call 555-0100."
---
```

**HOLD_REMINDERGST (Hold Reminder - Digest) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Reminder: [% IF holds && holds.size > 1 %]You have [% holds.size %] holds ready for pickup: [% FOREACH h IN holds %][% h.biblio.title %][% UNLESS loop.last %]; [% END %][% END %]. Expires [% holds.0.expirationdate | $KohaDates %][% ELSE %]You have a hold for [% biblio.title %] ready for pickup. Expires [% hold.expirationdate | $KohaDates %][% END %]."
---
```

**HOLD_REMINDERGST (Hold Reminder - Digest) - Phone:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
call:
  script: "Hello [% borrower.firstname %]. [% branch.branchname %]. Reminder: [% IF holds && holds.size > 1 %]You have [% holds.size %] holds ready for pickup: [% FOREACH h IN holds %][% h.biblio.title %][% UNLESS loop.last %], [% END %][% END %]. Expires [% holds.0.expirationdate | $KohaDates %][% ELSE %]You have a hold for [% biblio.title %] ready for pickup. Expires [% hold.expirationdate | $KohaDates %][% END %]. Call 555-0100."
---
```

**MEMBERSHIP_EXPIRY (Membership Expiring) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Your membership expires [% borrower.dateexpiry | $KohaDates %]. Please renew to continue using library services."
---
```

**MEMBERSHIP_EXPIRY (Membership Expiring) - Phone:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
call:
  script: "Hello [% borrower.firstname %]. [% branch.branchname %]. Your membership expires [% borrower.dateexpiry | $KohaDates %]. Please renew to continue using library services. Call 555-0100."
---
```

**MEMBERSHIP_RENEWED (Membership Renewed) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Your membership has been renewed. New expiry date: [% borrower.dateexpiry | $KohaDates %]. Thank you!"
---
```

**MEMBERSHIP_RENEWED (Membership Renewed) - Phone:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
call:
  script: "Hello [% borrower.firstname %]. [% branch.branchname %]. Your membership has been renewed. New expiry date: [% borrower.dateexpiry | $KohaDates %]. Thank you! Call 555-0100."
---
```

**WELCOME (New Member) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Welcome to [% branch.branchname %]! Your library card number is [% borrower.cardnumber %]. Visit us soon!"
---
```

**WELCOME (New Member) - Phone:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
call:
  script: "Hello [% borrower.firstname %]. Welcome to [% branch.branchname %]! Your library card number is [% borrower.cardnumber %]. We're excited to have you as a member. Call 555-0100."
---
```

#### Account and Hold Message Types

**ACCOUNT_CREDIT (Account Credit) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Credit of $[% account.amount %] applied to your account. Description: [% account.description %]. New balance: $[% account.amountoutstanding %]."
---
```

**ACCOUNT_DEBIT (Account Debit) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Charge of $[% account.amount %] added to your account. Description: [% account.description %]. Outstanding balance: $[% account.amountoutstanding %]."
---
```

**ACCOUNT_PAYMENT (Payment Received) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Payment of $[% account.amount %] received. Description: [% account.description %]. Outstanding balance: $[% account.amountoutstanding %]."
---
```

**ACCOUNT_WRITEOFF (Account Write-off) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Account write-off of $[% account.amount %] processed. Description: [% account.description %]. Outstanding balance: $[% account.amountoutstanding %]."
---
```

**ACCOUNTS_SUMMARY (Account Summary) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Account Summary - Outstanding balance: $[% account.total_balance %]. [% account.transaction_count %] outstanding transactions. Please pay at your convenience."
---
```

**HOLDPLACED (Hold Placed) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Hold placed for [% biblio.title %]. You will be notified when ready for pickup. Expires [% hold.expirationdate | $KohaDates %]."
---
```

**HOLDPLACED_PATRON (Hold Placed - Patron) - SMS:**
```yaml
---
CirriusImpact: yes
patron: [% borrower.borrowernumber %]
sms:
  text: "[% branch.branchcode %]: Hold placed for [% biblio.title %]. You will be notified when ready for pickup. Expires [% hold.expirationdate | $KohaDates %]."
---
```

**Note:** All additional message types automatically populate `itemsID`, `biblionumber`, `title`, and `date` fields by querying the appropriate database tables (reserves, borrowers, issues, accountlines).

### Step 7: Test Message Processing

- Create a few Hold Reservations and Checkin the items to create a Hold Notification.

Run the message queue processor:

```bash
sudo koha-shell INSTANCE -c "/usr/share/koha/bin/cronjobs/process_message_queue.pl"
```

Check the results:

```bash
ls -l /var/lib/koha/INSTANCE/CirriusImpact_archive/
tail -f /var/lib/koha/INSTANCE/CirriusImpact_archive/*.log
```

**Expected results:**
- ✅ No "regional phone numbers" error
- ✅ No "$self HASH" references in log
- ✅ CSV files created with message data
- ✅ Log files showing successful SFTP uploads
- ✅ All message fields populated (itemsID, title, phone, etc.)

**Check the output:**
```bash
# View CSV
cat ~/CirriusImpact_archive/*.csv | tail -10

# Check log
tail -50 ~/CirriusImpact_archive/*.log
```

## Verification

This was already done in Step 3 above, but lets re-run the verification to confirm:

```
✓ SMS::Send::US::CirriusImpact driver is installed (current)
✓ SMS::Send::CirriusImpact driver is installed (legacy)
✓ All required Perl modules found
✓ All plugin files present
✓ All checks passed!
```

**Note:** No Warnings should be present at this time.

## Driver Choice Guide

### Which Driver Should I Use?

**US::CirriusImpact** (Recommended for most users)
- ✅ Accepts: 555-0103, (731) 555-1212, +1 555-0103, +44...
- ✅ Works with: US regional AND international numbers
- ✅ No + prefix required
- ✅ Best for: US libraries, mixed environments

**CirriusImpact** (International only)
- ✅ Accepts: +1 555 0100, +44 20 1234 5678, +61...
- ❌ Requires: + prefix on ALL numbers
- ✅ Best for: Strictly international deployments

**Both drivers are automatically installed** when you upload the KPZ file. No manual installation required!

## Troubleshooting

### Error: "SMS::Send driver CirriusImpact does not exist" or "US::CirriusImpact does not exist"

**Note:** This warning is typically expected and can be safely ignored. The plugin uses the `before_send_messages` hook which runs before Koha's SMS::Send fallback mechanism.

**If you need to verify drivers are installed:**

The SMS drivers are automatically extracted when you install the KPZ. They should be at:
- `/var/lib/koha/{instance}/plugins/SMS/Send/CirriusImpact.pm`
- `/var/lib/koha/{instance}/plugins/SMS/Send/US/CirriusImpact.pm`

If they're missing, reinstall the plugin KPZ file. The drivers are included in the package and automatically extracted during installation.

### Error: "Cannot use regional phone numbers with an international driver"

**Cause:** Using `SMSSendDriver = 'CirriusImpact'` with numbers like 555-0100

**Fix:** Change to US driver:
```
SMSSendDriver = 'US::CirriusImpact'
```

### "SFTP FAILED"

**Check:**
- Prefer **Claim / Re-claim** so Connection is filled from the Portal
- An SFTP server is selected on Configure → Connection
- The transport's settings and last status in Administration → File transports
- Network connectivity to the CirriusImpact SFTP endpoint (port 222 unless changed)
- Correct Library ID (Type 2: root only)

### No messages processed

**Check:**
1. Notice templates have `CirriusImpact: yes` header
2. Patron has SMS (and/or phone) preferences enabled
3. Configure → **Branch services**: home branch has SMS and/or Outbound enabled
4. Messages are in pending status (failed rows for disabled branches are expected)

### Empty CSV files

**Check:**
1. Notice YAML is properly formatted
2. Patrons have contact information (phone/email)
3. Branch services matrix has the sending branch enabled
3. Run with verbose mode:
   ```bash
   CirriusImpact_VERBOSE=1 sudo koha-shell INSTANCE -c "/usr/share/koha/bin/cronjobs/process_message_queue.pl"
   ```

## Support

- **Installation issues**: See INSTALL.md
- **Plugin configuration**: Contact ByWater Solutions
- **CirriusImpact service**: Contact CirriusImpact Support

## Next Steps

After successful installation:

1. **Set up patron preferences**: Ensure patrons have SMS numbers and preferences set
2. **Customize templates**: Adjust notice templates for your library's needs
3. **Schedule cronjob**: Add to crontab to run every 5 minutes
4. **Monitor logs**: Check archive directory regularly for issues

## Quick Reference

**Message Queue:**
```bash
# Run manually
sudo koha-shell INSTANCE -c "/usr/share/koha/bin/cronjobs/process_message_queue.pl"

# View recent logs
tail -20 /var/lib/koha/INSTANCE/CirriusImpact_archive/*.log | tail -20
```

**Check Messages:**
```bash
# List archive files
ls -ltr /var/lib/koha/INSTANCE/CirriusImpact_archive/

# View latest CSV
cat /var/lib/koha/INSTANCE/CirriusImpact_archive/*.csv | tail -1
```

**Test Mode:**
```bash
# Don't update message status (for testing)
CirriusImpact_TEST_MODE=1 sudo koha-shell INSTANCE -c "/usr/share/koha/bin/cronjobs/process_message_queue.pl"
```

---

**Version: 1.1.9  
**Updated:** October 11, 2025  
**Author:** Example User, CirriusImpact, LLC

