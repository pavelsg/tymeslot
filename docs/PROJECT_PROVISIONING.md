# Project provisioning RPC v1

A trusted operator can reconcile accounts for one hosting project on a running Tymeslot installation. Use an image or packaged release built from a revision that includes `Tymeslot.Release.provision_users_file/2` and all project provisioning migrations. Pin the tested release revision or image digest when wiring deployment automation. The report's `schema_version` identifies the wire contract independently of the release version.

## Establish the initial administrator

On a fresh installation, restrict access to the operator and register a dedicated administrator through the native signup flow before applying project manifests. Verify that the operator can sign in and access `/admin`, then configure public registration for the deployment. Keep the administrator outside project manifests.

Provisioning creates only verified ordinary users and preserves existing roles. It leaves the native first-user bootstrap marker untouched. Removing all provisioned accounts leaves a separate administrator in place. If the database becomes empty while the bootstrap is still open, the next eligible native signup can become admin. Once the bootstrap closes, account deletion cannot reopen it. See [Administrator setup and recovery](ADMIN.md#set-up-the-administrator-before-provisioning-projects) for the operator sequence and recovery commands.

## Stage and invoke

1. Make a separate directory for each invocation, with mode `0700`. Put the UTF-8 manifest in a regular file with mode `0600`. The release OS user must be able to read it. The manifest limit is 1 MiB.
2. Stage logo files under the same directory. Use paths relative to the manifest's directory and supply the SHA-256 digest of the original file bytes as 64 hex digits. The run directory and files under it must be free of symlinks. Tymeslot rejects absolute logo paths, traversal, digest mismatches, and images outside its native upload limits.
3. Pass only the absolute manifest path and an explicit boolean `check`. Run the following commands as the release user inside the running release. In Docker, use `docker exec -u app tymeslot` before `bin/tymeslot`. Omit `-t` so stdout and stderr stay separate. Use `rpc` so the work runs on the live node.

   ```sh
   bin/tymeslot rpc 'Tymeslot.Release.provision_users_file("/app/data/provision/check-01/manifest.json", check: true)'
   bin/tymeslot rpc 'Tymeslot.Release.provision_users_file("/app/data/provision/apply-01/manifest.json", check: false)'
   ```

4. Capture process status, stdout, and stderr separately. Keep the staging directory intact until the remote invocation has finished, including after any client disconnect. Remove it once the run has settled, including after a refusal. Keep manifests, hashes, credentials, and raw command diagnostics out of deployment logs, diffs, and artifacts.

Check mode validates the whole manifest and predicts changes without persistent writes, asset uploads, outbound provider requests, or jobs. External verification is deferred. Apply repeats preflight before doing any work, then reconciles each account and its declared resources independently. Apply can commit some changes before reporting a failure. A matching reapply skips provider tests, uploads, writes, and jobs.

## Manifest

This example uses placeholders for credentials and a source file digest. The operator's staging process supplies the actual values.

```json
{
  "schema_version": 1,
  "project_id": "studio",
  "branding": {
    "logo": {
      "file": "assets/logo.png",
      "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    },
    "theme": {"name": "paper", "settings": {"color_scheme": "paper_ocean"}},
    "email": {
      "name": "Studio",
      "accent_color": "#2563EB",
      "logo": {
        "file": "assets/logo.png",
        "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
      }
    }
  },
  "accounts": {
    "bookings@example.com": {
      "account": {"name": "Studio", "locale": "en", "password_hash": "<creation-only bcrypt hash>"},
      "profile": {
        "username": "studio",
        "full_name": "Studio Bookings",
        "timezone": "Europe/Madrid",
        "content_locale": "en",
        "allowed_embed_domains": ["studio.example.com"]
      },
      "availability": {
        "weekly": {
          "monday": ["09:00-13:00", "14:00-17:00"],
          "tuesday": ["09:00-17:00"],
          "saturday": [],
          "sunday": []
        },
        "buffer_before_minutes": 15,
        "buffer_after_minutes": 15,
        "min_advance_hours": 3,
        "advance_booking_days": 90
      },
      "smtp": {
        "host": "smtp.example.com",
        "security": "starttls",
        "username": "bookings@example.com",
        "password": "<SMTP password>",
        "from_address": "bookings@example.com",
        "from_name": "Studio Bookings",
        "enabled": true
      },
      "calendars": {
        "work": {
          "provider": "caldav",
          "name": "Studio Calendar",
          "base_url": "https://dav.example.com",
          "username": "bookings@example.com",
          "password": "<CalDAV app password>",
          "calendar_paths": ["/calendars/studio/work/"],
          "enabled": true
        },
        "gmail-personal": {
          "provider": "ics_url",
          "name": "Gmail Personal",
          "subscription_url": "https://example.org/calendar.ics",
          "enabled": true
        }
      }
    }
  }
}
```

The project ID matches `^[a-z][a-z0-9-]{0,19}$`. `accounts` is a nonempty object keyed by email, trimmed and lowercased for lookup. Duplicate JSON keys, duplicate normalized addresses, unknown fields, `null`, and values of the wrong type are rejected. Omitted resources and fields are left alone, subject to the creation defaults below.

| Resource | What apply does |
| --- | --- |
| Account and profile | A new account requires a canonical 60-character `$2a$` or `$2b$` bcrypt hash with a two-digit cost from `04` through `31`. Tymeslot stores it as supplied and creates a verified ordinary user, including on an empty installation. The existing account keeps its password, authentication methods, verification and roles. Apply claims a named account for the project by email and native user ID. Another project's claim or a stale binding is a conflict. Profile creation seeds the native 30-minute Intro call once. Later meeting-type edits and deletions are preserved. Preflight checks the existing owner's username-change quota without using an attempt. Apply enforces the same quota. An unchanged username uses no quota. |
| Default availability | An account's optional `availability` manages its default schedule's weekly hours and booking policy. See [Default availability](#default-availability). |
| Booking brand and embeds | Top-level `branding.logo` and `branding.theme` apply to each account's profile booking page. An account's optional `branding` accepts its own logo and theme. Preflight validates project settings independently of account overrides. An account logo replaces the inherited logo. With the same theme, account settings override project settings by key. A palette is a single choice. Supply either `color_scheme` or `custom_palette_seed` in a settings block. An account palette choice replaces the inherited palette. A named scheme clears any saved custom seed. If neither field is supplied or inherited, the saved palette is preserved. A different theme uses its own settings and any account overrides. A logo needs a compatible theme, such as Paper. Bookings use the deployment's shared hostname. `allowed_embed_domains` is the complete allowlist, and `[]` disables embedding. |
| Booking email brand | Top-level `branding.email` sets the shared email brand for the project. See [Booking email branding](#booking-email-branding). |
| Custom SMTP | For changes that test or activate a sender, enable the instance setting through `CUSTOM_SENDER_ENABLED=true` or the admin UI and grant the owner access if a feature checker is configured. A changed candidate is tested only against the verified owner's address. `starttls` uses port 587 and `implicit_tls` uses port 465. On the same host and port, omitted credentials retain their stored values. Supply both credentials for a new host or port. An omitted `enabled` preserves activation on updates and defaults to `false` on creation. `{"enabled": false}` alone pauses the sender and keeps its settings. Owner change notices follow the native lifecycle. [Custom sender settings](CUSTOM_SENDER.md) |
| CalDAV | Each managed key is an account-scoped lowercase slug of up to 255 bytes. New integrations require `provider: "caldav"`, a name, an explicit HTTPS URL, a username, and a password. They default to active. With no declared paths, a new integration selects the discovered collections. On update, an omitted list preserves selection. A supplied list selects exactly those collections and must retain any calendar already used as a booking target. Native CalDAV setup requires at least one selected collection. Read-only calendars can block time. A UI-created integration using the same account causes a conflict, including when paused. Before changing an existing integration's endpoint or username, pause it in a separate apply and wait for owner activity to settle. Supply both `username` and `password` explicitly when changing the connection origin (scheme, host, or effective port). Same-origin updates retain omitted credentials. Use a fresh key when the old integration has existing booking references, queued writes, or a running sync. Password rotation on the same account uses the usual connection and discovery checks. If the recorded account ID disagrees with the stored endpoint or username, provisioning reports `calendar_conflict`. Pause the integration in the dashboard and reconnect it with verified credentials to repair the binding. A successful account replacement or repair discards the old cached events and sync state. |

### Default availability

Each key in `weekly` is a lowercase weekday name from `monday` through `sunday`. A supplied array replaces that day's recurring hours and breaks. Use same-day `HH:MM-HH:MM` intervals from `00:00` through `23:59` in the profile's timezone. The timezone can be set in the same manifest under `profile.timezone`. Invalid times, reversed or zero-length intervals, and overlaps are refused. Interval order is immaterial, and touching intervals form one continuous window. An empty array closes the weekday's recurring hours.

Omitted weekdays and policy fields keep their saved values. A new profile starts with native defaults, including working hours of 09:00–17:00 Monday through Friday. Both buffers accept 0–120 minutes, minimum notice accepts 0–168 hours, and the advance booking window accepts 1–365 days. An empty `availability` or `weekly` object manages no settings by itself.

Split hours use native weekly breaks for the gaps. Booking slot alignment and date-specific overrides keep their native behavior. A date override, extra availability, or overnight hours on an omitted preceding weekday can still offer time on a weekday whose recurring hours were closed. A date with custom hours retains those hours and still uses the applicable weekly breaks. Additional schedules, explicit meeting-type schedule and policy overrides, and date-specific records are preserved.

Check and apply validate every account before any write. Availability changes commit together for the account after profile reconciliation. The availability resource can report `would_create` or `created` when customizing a newly bootstrapped schedule, and `would_update` or `updated` for changes to an existing one. An equivalent reapply is `unchanged`, including when the supplied intervals are reordered. An existing profile without a default schedule reports `dependency_failed` for nonempty declarations. If the default schedule or a managed field changes to a conflicting value between preflight and apply, the resource reports `concurrent_change`. The report retains the outcomes of any other resources already committed.

### Booking email branding

The organizer's current project binding selects the brand when Tymeslot renders a booking confirmation, reminder, cancellation, or rescheduling email. Accounts in the same project use the same brand, including accounts left out of the current manifest. Password resets, account and security notifications keep the platform brand. Sender selection, including per-user SMTP, follows its existing rules.

Supply any combination of `name`, `accent_color`, and `logo` under top-level `branding.email`. The name is trimmed and allows 1–60 characters with no control characters. The accent accepts `#RGB` or `#RRGGBB`. The logo uses the same staged path and original source digest rules as the booking page logo. It is stored as a metadata-cleaned inline PNG at most 400 pixels wide or high. Animated sources use their first frame. An email logo is independent of the booking page theme and can point to the same staged file.

Every omitted attribute keeps its saved value. An attribute that has never been set falls back to the current platform email setting. Projects without an email brand use the existing booking email defaults, including the booking-page accent where applicable. Omit `branding.email` or use an empty object to leave the brand untouched. RPC v1 has no field to clear an individual override. The project brand is stored independently of individual accounts and remains available to other organizers bound to the project when an account is removed.

Check validates staged email logos and reports the predicted change without writes, uploads, jobs, or provider calls. Apply writes the shared brand once after reconciling the accounts, provided at least one declared account successfully reconciled its identity and retains its project binding. Other account or resource changes may already have committed if the brand fails to apply. A reapply with the same normalized fields and source checksum skips image conversion and the database write. Concurrent writes converge when the requested values match and report `concurrent_change` when a declared field has drifted to a conflicting value since preflight.

### Read-only calendar subscriptions

Add one `ics_url` entry per feed under the account's `calendars` map. A new entry requires `provider`, `name`, and `subscription_url`. It starts enabled unless `enabled` is `false`, and its busy events block availability after the initial sync. The feed can never receive bookings or replace the account's SOGo or other writable booking destination. The importer supports event feeds (`VEVENT`). A feed containing only `VFREEBUSY` is refused during verification.

Check mode validates the URL and checks ownership and duplicates locally. Apply tests a new or changed URL before saving it, subject to the native per-user connection-test budget. The URL is encrypted, including its path and query, and is omitted from reports. `webcal://` URLs are normalized to `https://`. The native calendar network policy applies. Check and unchanged reapply make no feed requests or enqueue sync jobs. An enabled subscription is refreshed in the background on the native polling schedule, about every 30 minutes.

Omitted fields keep their saved values. A URL may appear once per account, including in paused or dashboard-created subscriptions. Provisioning does not adopt existing dashboard subscriptions. Pause a managed subscription in a separate apply before replacing its URL, and wait for any active sync to finish. A successful replacement clears the old feed's cached events. A revoked URL flagged by the sync worker is reported as `calendar_reauth_required` when the declaration would leave it enabled without a changed URL.

## Deployment assumptions and limits

- Use the release's native `user_sending_identities` schema. The RPC includes no migration for fork installations that still use a legacy SMTP settings table.
- The operator controls the manifest and the staged files. Tymeslot binds accounts by normalized email and native user ID. Account erasure leaves a claim that prevents a stale manifest from recreating the account or adopting a new user at the same address.
- Preflight validates project settings independently for every listed account. A named project theme uses the profile's saved customization for that theme, including when switching back to it. An unnamed project theme uses the current theme, or the native default for a new profile. If the applicable theme has no saved customization, its native defaults supply omitted values. For example, a project that supplies only a Quill `background_value` uses each profile's saved `background_type`, or Quill's default gradient. Include both fields if the project needs the same background type across accounts. Each account's context must accept the project settings even if its override replaces them or selects a different theme. Invalid project settings yield `unsupported_theme_option` on `manifest` in check and apply before any account is applied.
- Preflight is a read-only preview. PostgreSQL reads the account, ownership claim, profile, and requested username occupancy from one statement snapshot. Apply compares that original account and profile against the locked rows. An identical update can return unchanged once the same project has committed the requested identity. If a declared field changed and the identity still needs reconciliation, apply can fail that account with `concurrent_change`. Omitted account and profile fields are excluded from this comparison. A conflicting or stale claim reports `account_claim_conflict`.
- Preflight prepares branding, SMTP, and calendar plans once, each from its own local state read. Their native revision and ownership checks still apply. The preview does not reserve a username or lock provider configuration. Run deployments for the same project serially when possible. If invocations overlap during provider verification or a write, a resource can report `concurrent_change` even if both declarations match. Review current state with a fresh check when the other invocation has settled. Earlier accounts or resources may already have committed, as reflected in the apply report.
- The report uses the v1 envelope and statuses. The error vocabulary includes `username_rate_limited` and `calendar_reauth_required`. Callers that enumerate permitted codes must include both before invoking this release.

### Reconnecting legacy CalDAV integrations

Older Tymeslot migrations stored CalDAV account IDs as the endpoint alone or as the endpoint followed by `||<row_id>`. An unmanaged integration can rotate its password in the dashboard when the endpoint and stored login both match. After successful verification, Tymeslot normally records the native account ID on the same row. This keeps bookings, selected calendars, sync state, and preferences when the owner's selections stay the same.

An ID suffix equal to the row ID is ambiguous with a numeric login. Tymeslot accepts a matching native binding as usual. Otherwise, it recognizes the row-ID form only if the row predates the original account-ID migration as recorded in that database. Rows with an unreadable stored login or an unproven binding still use the existing replacement safeguards. Managed integrations continue to require a consistent account binding.

Upgrades need no additional data migration. The dashboard can normalize the ID during a verified reconnect under the existing lock and duplicate checks. If the full native ID exceeds the database column's length, the reconnect preserves the historical ID and application-level duplicate checks still compare the stored connection.

## Interpret the result

With a valid mode, a completed invocation writes exactly one UTF-8 JSON object and one terminating newline to stdout. This includes handled failures, which exit zero with `ok: false`. Missing or nonboolean `check` is rejected before provisioning, without a report.

Every report supplies `schema_version`, `project_id`, `mode`, `ok`, `changed`, `changes_may_have_occurred`, `accounts`, and `errors`. `mode` is `"check"` or `"apply"`. `accounts` maps normalized emails to `booking.page_published` and `resources`. Resource names are `account`, `profile`, `availability`, `branding`, `email_branding`, `smtp` and `calendars.<key>`. Statuses are `unchanged`, `would_create`, `would_update`, `created`, `updated`, `failed`, and `blocked`. Check results may add `"verification": "deferred"` to a prediction that needs a live provider. `booking.page_published` reflects the stored publication stamp and is nullable for a prospective account. A published link can still have no bookable slots.

The shared `email_branding` resource appears once for a nonempty email brand declaration. Check and preflight account refusals attach it to the first normalized email in lexical order. Apply uses the first successfully reconciled account in that order. If no account reconciles, the first declared account reports it as `blocked`. Invalid email brand fields or assets report a manifest-level `invalid_manifest` or `invalid_logo`.

Failed and blocked resources have matching entries in `errors` containing only `account`, `resource`, and `code`. A manifest-level failure uses `account: null`, `resource: "manifest"`, and `accounts: {}`. The report uses `project_id: null` if it cannot identify the project safely. Where apply committed part of a resource before a later step failed, the resource status is `failed` and the top-level `changed` includes the known commit.

Codes include `invalid_manifest`, `account_claim_conflict`, `username_conflict`, `username_rate_limited`, `initial_hash_required`, `unsupported_theme_option`, `invalid_logo`, `smtp_feature_disabled`, `smtp_test_failed`, `calendar_conflict`, `calendar_reauth_required`, `calendar_test_failed`, `dependency_failed`, `concurrent_change`, and `outcome_unknown`.

`username_rate_limited` is reported on the account's `profile`. Retry after the native username-change window allows another attempt. If the quota runs out between preflight and apply, use the report's change flags and account results to see what committed.

An active managed CalDAV calendar flagged for reauthentication reports `status: "failed"` and `calendar_reauth_required` in both modes if the declaration would leave it active without a changed username or password. Other resources can still reconcile, so use `changed` and the per-resource results to distinguish a refusal from a partial apply. The flag is read from local state, and repeating the declaration makes no provider calls for that calendar. Reconnect in the dashboard or supply a changed credential. Check defers verification, and apply verifies the changed credential before saving it. A pause with `enabled: false` alone makes no provider call and preserves the flag. Resuming a flagged calendar requires recovery first or a changed credential in the same declaration.

`unchanged` describes configuration equality. Neither it nor `booking.page_published` establishes current provider connectivity or booking readiness. Healthy calendars with matching declarations make no provider calls.

Require exit zero, one framed report, the expected version, project and mode, and well-typed fields with consistent outcomes before interpreting the flags.

| Process and report | Caller action |
| --- | --- |
| Matching apply with `ok: true`, `changed: false`, and uncertainty false | Succeed with no change. |
| Matching report with `ok: true`, `changed: true`, and uncertainty false | Report predicted changes in check mode or committed changes in apply mode. |
| Matching apply with `ok: false`, `changed: true`, and uncertainty false | Fail the run as a known partial apply. Keep the sanitized results, correct the failed input, and rerun. |
| Matching report with `ok: false`, `changed: false`, and uncertainty false | Fail the run and surface the machine code. |
| Matching apply with `ok: false` and `changes_may_have_occurred: true` | Fail the run and preserve known commits. Inspect the uncertain resource before retrying. An SMTP test may have arrived when the relay's final acknowledgement was lost. |
| Nonzero exit, timeout, lost connection, missing or malformed stdout, multiple JSON objects, or mismatched version, project, or mode | Fail the run with an unknown invocation outcome. Wait for any remote work to settle and inspect state before retrying. A null project ID cannot confirm completion for an expected project. |

## Before wiring hosting automation

- Run the repository's migration and verification suites and the [packaged RPC gate](../scripts/provisioning_rpc/run.sh) against the release revision to be deployed. From the repository root, install the pinned browser tooling with `(cd assets && npm ci && npx playwright install chromium)` and run `RPC_BROWSER=1 scripts/provisioning_rpc/run.sh` to include the booking popup checks. The gate uses Docker, Bash, Python 3.10 or later, OpenSSL, and curl.
- The packaged gate compares committed application writes, non-cron enqueues, SMTP connections, CalDAV requests, and upload contents and metadata. Its disposable release completes booking availability reads before the browser finishes opening a popup. This keeps visitor traffic out of the RPC measurement. The gate observes production application code and uses local provider fixtures.
- Validate caller fixtures for check mode, create, converged apply, handled refusal, known partial apply, and unknown outcome. Confirm that caller cleanup leaves no staged inputs and retained output contains only sanitized results.
- On the target release, verify existing login and role preservation, the first provisioned account's ordinary role, the shared-host popup from allowed and disallowed origins, and preservation of owner-managed meeting types. Confirm that repeating a successful apply leaves state and provider traffic unchanged and that a corrected partial apply retries only failed work.
