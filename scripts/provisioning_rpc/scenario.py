#!/usr/bin/env python3
"""Exercise the v1 provisioning contract through a running packaged release."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from copy import deepcopy
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterator
import base64
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.request
import uuid


ROOT = Path(__file__).resolve().parents[2]
OWNER = "owner@example.net"
USERNAME = "studio-owner"
ALLOWED = "allowed.example.net"
PROJECT = "studio"
# Synthetic fixture bcrypt hashes, generated at cost 10 for the passwords below.
LOGIN = "provision-rpc-login-fixture"
HASH = "$2b$10$pwbvQp2o8h1.9.VjPlnqE.1kEsgXN2CrkMCNWwuOtvE68UBTdDShq"
OTHER_HASH = "$2b$10$2bSywTe3iCQiVlb93RIcfuLDQsa3MhvpqypOlqpr/AHQc1e6nyTmu"
SMTP_LOGIN = "provision-rpc-smtp-user"
SMTP_PASSWORD = "provision-rpc-smtp-secret"
DAV_LOGIN = "provision-rpc-dav-user"
DAV_PASSWORD = "provision-rpc-dav-secret"
BAD_DAV_PASSWORD = "provision-rpc-bad-dav-secret"
PROVIDER_BODY = "provision-rpc-provider-body-canary"
FEED_TOKEN = "provision-rpc-feed-token-canary"
WORK = "/calendars/owner/work/"
BUSY = "/calendars/owner/busy/"
ASSETS = ROOT / "test/support/fixtures/media"
LOGO = (ASSETS / "gps.png").read_bytes()
OTHER_LOGO = (ASSETS / "gps_portrait.jpg").read_bytes()
CODES = set("""
    invalid_manifest account_claim_conflict username_conflict username_rate_limited initial_hash_required
    unsupported_theme_option invalid_logo smtp_feature_disabled smtp_test_failed
    calendar_conflict calendar_reauth_required calendar_test_failed dependency_failed concurrent_change outcome_unknown
""".split())


class Failure(Exception):
    """A failed invariant with a sanitized description safe for CI output."""


def require(condition: Any, reason: str) -> None:
    """Raise a sanitized failure without rendering received values."""
    if not condition:
        raise Failure(reason)


def run(args: list[str], data: bytes | None = None) -> subprocess.CompletedProcess[bytes]:
    """Capture each stream independently and bound fixture tool execution."""
    return subprocess.run(args, input=data, capture_output=True, timeout=90, check=False)


def command(args: list[str], reason: str, data: bytes | None = None) -> bytes:
    """Return a successful fixture command's output and sanitize errors."""
    outcome = run(args, data)
    require(outcome.returncode == 0, reason)
    return outcome.stdout


def unique_fields(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    """Reject duplicate fields when parsing a report."""
    obj = dict(pairs)
    require(len(obj) == len(pairs), "duplicate field in report")
    return obj


def parse_report(stdout: bytes) -> dict[str, Any]:
    """Decode one complete JSON object followed by exactly one LF."""
    require(stdout.startswith(b"{") and stdout.endswith(b"}\n"), "report framing differs")
    require(stdout.count(b"\n") == 1, "report has more than one line")
    result = json.loads(stdout.decode("utf-8"), object_pairs_hook=unique_fields)
    require(isinstance(result, dict), "report is not an object")
    return result


def decision(exit_status: int, stdout: bytes, project: str, mode: str) -> str:
    """Classify a completed client invocation using the v1 decision table."""
    if exit_status != 0:
        return "unknown"
    try:
        result = parse_report(stdout)
        validate_report(result, project, mode)
    except (Failure, UnicodeError, ValueError, TypeError, KeyError):
        return "unknown"
    if result["changes_may_have_occurred"]:
        return "uncertain"
    if not result["ok"]:
        return "partial" if result["changed"] else "refused"
    return "changed" if result["changed"] else "unchanged"


def validate_report(result: dict[str, Any], project: str, mode: str) -> None:
    """Check correlation, status vocabulary, and agreement of report fields."""
    require(type(result["schema_version"]) is int and result["schema_version"] == 1, "wrong schema version")
    require(result["project_id"] == project and result["mode"] == mode, "report correlation failed")
    flags = (result["ok"], result["changed"], result["changes_may_have_occurred"])
    require(all(type(flag) is bool for flag in flags), "invalid report flag")
    accounts, errors = result["accounts"], result["errors"]
    require(isinstance(accounts, dict) and isinstance(errors, list), "invalid accounts or errors")
    successes = {"would_create", "would_update"} if mode == "check" else {"created", "updated"}
    failures = {}
    changed = False
    for email, entry in accounts.items():
        require(email == email.strip().lower() and "@" in email, "invalid report account")
        published = entry["booking"]["page_published"]
        require(type(published) is bool or published is None, "invalid publication status")
        require({"account", "profile"} <= entry["resources"].keys(), "missing required account resources")
        for name, resource in entry["resources"].items():
            require(valid_resource(name), "invalid resource name")
            status = resource["status"]
            require(status in successes | {"failed", "blocked", "unchanged"}, "unsupported status")
            if "verification" in resource:
                require(mode == "check" and status in successes and resource["verification"] == "deferred",
                        "invalid verification state")
            if status in {"failed", "blocked"}:
                failures[(email, name)] = status
            changed |= status in successes
    reported = set()
    error_codes = set()
    for error in errors:
        code, key = error["code"], (error["account"], error["resource"])
        require(code in CODES, "unexpected error code")
        error_codes.add(code)
        if key == (None, "manifest"):
            require(not accounts and len(errors) == 1, "malformed manifest refusal")
        else:
            require(key in failures, "error has no corresponding failed or blocked resource")
            if failures[key] == "blocked":
                require(code == "dependency_failed", "incorrect blocked code")
            reported.add(key)
    require(reported == set(failures), "resource failure is missing an error")
    require(result["ok"] == (not errors) and bool(accounts or errors), "inconsistent report success")
    require(result["changes_may_have_occurred"] == (mode == "apply" and "outcome_unknown" in error_codes),
            "inconsistent uncertainty flag")
    require((mode == "apply" or "outcome_unknown" not in error_codes), "check cannot be uncertain")
    if changed or not failures or mode == "check":
        require(result["changed"] == changed, "inconsistent changed flag")


def valid_resource(name: str) -> bool:
    """Check a v1 resource key without interpreting arbitrary report data."""
    return name in {"account", "profile", "availability", "branding", "email_branding", "smtp"} or bool(
        re.fullmatch(r"calendars\.[a-z0-9]+(?:-[a-z0-9]+)*", name)
    )


def redacted(*chunks: bytes) -> None:
    """Check streams and snapshots for synthetic inputs and common encodings."""
    for secret in (HASH, OTHER_HASH, LOGIN, SMTP_PASSWORD, SMTP_LOGIN, DAV_PASSWORD, BAD_DAV_PASSWORD,
                   f"{DAV_LOGIN}:{DAV_PASSWORD}", f"{DAV_LOGIN}:{BAD_DAV_PASSWORD}",
                   f"{SMTP_LOGIN}:{SMTP_PASSWORD}", f"\0{SMTP_LOGIN}\0{SMTP_PASSWORD}", PROVIDER_BODY, FEED_TOKEN):
        raw = secret.encode()
        for encoded in (raw, base64.b64encode(raw), base64.urlsafe_b64encode(raw)):
            require(all(encoded not in output for output in chunks), "fixture secret escaped redaction")


@dataclass(frozen=True)
class Observation:
    """Side-effect counters captured outside fixture and browser writes."""

    database: dict[str, int]
    jobs: int
    providers: dict[str, Any]
    uploads: bytes


@dataclass(frozen=True)
class Release:
    """Names and helper commands for the private Docker round trip."""

    app: str
    db: str
    fixture: str
    base_url: str
    working_directory: str = "/app"
    cli: str = "bin/tymeslot"
    data_directory: str = "/app/data"

    def app_exec(self, *args: str, stdin: bool = False) -> list[str]:
        """Address the release container as its unprivileged application user."""
        return ["docker", "exec", *(["-i"] if stdin else []), "--user", "app",
                "--workdir", self.working_directory, self.app, *args]

    def rpc_cmd(self, script: str, verb: str = "rpc") -> list[str]:
        """Invoke the packaged release CLI without a TTY."""
        return self.app_exec(self.cli, verb, script)

    def rpc(self, script: str, verb: str = "rpc") -> subprocess.CompletedProcess[bytes]:
        """Run a release term and check both captured streams for secret leakage."""
        result = run(self.rpc_cmd(script, verb))
        redacted(result.stdout, result.stderr)
        return result

    def sql(self, sql: str) -> bytes:
        """Query the disposable database with fixture SQL only."""
        return command(["docker", "exec", "-i", self.db, "psql", "-U", "tymeslot", "-d", "tymeslot",
                        "-X", "-qAt", "-v", "ON_ERROR_STOP=1"], "fixture SQL failed", sql.encode())

    def stats(self, **control: str) -> dict[str, Any]:
        """Read fixture counters or change its response policy over loopback."""
        script = """
import sys, urllib.request
url = 'http://127.0.0.1:8080/'
if len(sys.argv) > 1:
    request = urllib.request.Request(url + 'control', data=sys.argv[1].encode(),
                                     headers={'Content-Type': 'application/json'})
    urllib.request.urlopen(request, timeout=5).close()
with urllib.request.urlopen(url + 'stats', timeout=5) as response:
    sys.stdout.buffer.write(response.read())
"""
        args = ["docker", "exec", self.fixture, "python3", "-c", script]
        if control:
            args.append(json.dumps(control))
        return json.loads(command(args, "fixture status or control failed"))

    @contextmanager
    def stage(self, declaration: dict[str, Any] | bytes,
              assets: dict[str, bytes] | None = None) -> Iterator[str]:
        """Stage a private manifest/assets on the release and remove on exit."""
        directory = "/run/tymeslot/provision/" + uuid.uuid4().hex
        manifest = directory + "/manifest.json"
        command(self.app_exec("mkdir", "-m", "0700", directory), "failed to mkdir staging")
        try:
            files = {"manifest.json": declaration if isinstance(declaration, bytes) else json.dumps(declaration).encode()}
            files.update(assets or {})
            for name, payload in files.items():
                command(self.app_exec("sh", "-c", 'umask 077; cat > "$1"', "sh", f"{directory}/{name}", stdin=True),
                        "failed to write staged input", payload)
            yield manifest
        finally:
            command(self.app_exec("rm", "-rf", directory), "failed to remove private stage")

    def provision(self, manifest: str, mode: str) -> subprocess.CompletedProcess[bytes]:
        """Pass only the private file path and boolean mode to the actual RPC."""
        return self.rpc(provision_expr(manifest, mode))

    def apply(self, declaration: dict[str, Any], mode: str = "apply", expected: str = "changed",
              assets: dict[str, bytes] | None = None) -> dict[str, Any]:
        """Stage one invocation and assert its expected caller decision."""
        with self.stage(declaration, assets) as path:
            result = self.provision(path, mode)
        status = decision(result.returncode, result.stdout, declaration["project_id"], mode)
        require(status == expected, f"packaged {mode} expected {expected}, got {status} "
                f"(exit {result.returncode}, {report_diagnostics(result.stdout, declaration['project_id'], mode)})")
        return parse_report(result.stdout)

    def observe(self) -> Observation:
        """Snapshot committed DML, non-cron enqueues, provider calls, and uploads."""
        database, jobs = json.loads(self.sql("""
WITH totals AS (
  SELECT table_name, operation, count(*) AS writes
  FROM rpc_fixture_writes GROUP BY table_name, operation
)
SELECT json_build_array(
  coalesce(json_object_agg(table_name || ' ' || operation, writes)
           FILTER (WHERE (table_name, operation) <> ('oban_jobs', 'INSERT')), '{}'),
  coalesce(sum(writes) FILTER (WHERE (table_name, operation) = ('oban_jobs', 'INSERT')), 0)
) FROM totals;
"""))
        # Include change times and inodes so a same-byte rewrite or a
        # temporary file created and removed in this tree is observable.
        files = command(self.app_exec("sh", "-ec", """
find "$1" -type f -exec sha256sum {} +
find "$1" -exec stat --format='%n %i %s %y %z' {} +
""", "sh", f"{self.data_directory}/uploads"), "failed to observe uploads")
        return Observation(database, jobs, self.stats(), b"\n".join(sorted(files.splitlines())))

    def assert_no_effects(self, before: Observation, label: str) -> None:
        """Identify the observed effect without printing SQL, paths, or provider data."""
        after = self.observe()
        writes = sorted(key for key, value in after.database.items() if value != before.database.get(key))
        require(after.database == before.database, f"{label}: database writes " + ", ".join(writes))
        require(after.jobs == before.jobs, f"{label}: non-cron jobs were enqueued")
        changed = sorted(key for key, value in after.providers.items() if value != before.providers[key])
        require(not changed, f"{label}: provider traffic " + ", ".join(changed))
        require(after.uploads == before.uploads, f"{label}: uploads changed")


def provision_expr(path: str, mode: str) -> str:
    """Construct the release expression from a generated path and known mode."""
    return f"Tymeslot.Release.provision_users_file({json.dumps(path)}, check: {'true' if mode == 'check' else 'false'})"


def report_diagnostics(stdout: bytes, project: str, mode: str) -> str:
    """Classify a shape failure without printing untrusted fields."""
    try:
        report = parse_report(stdout)
        validate_report(report, project, mode)
        codes = sorted({entry["code"] for entry in report["errors"]})
        return f"codes {codes}"
    except Failure as error:
        line_feeds = stdout.count(b"\n")
        return f"{error}, stdout bytes {len(stdout)}, line feeds {line_feeds}"
    except (UnicodeError, ValueError, TypeError, KeyError) as error:
        return f"{type(error).__name__}, stdout bytes {len(stdout)}"


def install_write_probe(release: Release) -> None:
    """Observe row-level DML even if updates preserve all column values."""
    release.sql("""
CREATE TABLE rpc_fixture_writes (table_name text NOT NULL, operation text NOT NULL);
CREATE FUNCTION observe_rpc_fixture_write() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_TABLE_NAME = 'oban_jobs' THEN
    IF TG_OP = 'INSERT' THEN
      IF NEW.meta @> '{"cron": true}'::jsonb THEN RETURN NULL; END IF;
    ELSIF TG_OP = 'DELETE' THEN
      IF OLD.args->>'action' IS DISTINCT FROM 'send_custom_sender_changed' THEN RETURN NULL; END IF;
    ELSIF NEW.args->>'action' IS DISTINCT FROM 'send_custom_sender_changed' THEN RETURN NULL;
    ELSIF OLD.state IN ('scheduled', 'retryable') AND NEW.state = 'available' AND
          (to_jsonb(OLD) - 'state') = (to_jsonb(NEW) - 'state') THEN
      -- Even when dispatch is paused, Oban's autonomous Stager promotes due
      -- jobs. No args or other row data can change on this transition.
      RETURN NULL;
    END IF;
  END IF;
  INSERT INTO rpc_fixture_writes VALUES (TG_TABLE_NAME, TG_OP);
  RETURN NULL;
END $$;
DO $$
DECLARE fixture_table text;
BEGIN
  FOR fixture_table IN
    SELECT tablename FROM pg_tables WHERE schemaname = 'public'
      -- Oban renews its leadership lease on a timer even with queues paused.
      AND tablename NOT IN ('rpc_fixture_writes', 'oban_jobs', 'oban_peers')
  LOOP
    EXECUTE format('CREATE TRIGGER provisioning_fixture_dml AFTER INSERT OR UPDATE OR DELETE ON %I
                    FOR EACH ROW EXECUTE FUNCTION observe_rpc_fixture_write()', fixture_table);
  END LOOP;
END $$;
-- Record every non-cron enqueue and keep watching SMTP change notices for
-- unexpected edits or deletes, separately from Oban's own housekeeping.
CREATE TRIGGER provisioning_fixture_jobs AFTER INSERT OR UPDATE OR DELETE ON oban_jobs
  FOR EACH ROW EXECUTE FUNCTION observe_rpc_fixture_write();
""")


def smtp() -> dict[str, Any]:
    """Return the enabled STARTTLS fixture identity."""
    return {"enabled": True, "host": "smtp.example.com", "security": "starttls", "username": SMTP_LOGIN,
            "password": SMTP_PASSWORD, "from_address": "bookings@example.net", "from_name": "Studio"}


def calendar(password: str = DAV_PASSWORD) -> dict[str, Any]:
    """Request both a writable destination and a busy-time calendar."""
    return {"name": "Work", "provider": "caldav", "base_url": "https://dav.example.com", "username": DAV_LOGIN,
            "password": password, "calendar_paths": [WORK, BUSY]}


def account(username: str) -> dict[str, Any]:
    """Use native Intro meeting bootstrap and the fixture's allowed embed domain."""
    return {"account": {"name": "Studio Owner", "locale": "en", "password_hash": HASH},
            "profile": {"username": username, "timezone": "Etc/UTC", "allowed_embed_domains": [ALLOWED]}}


def manifest(email: str, declaration: dict[str, Any], project: str = PROJECT) -> dict[str, Any]:
    """Wrap one owner declaration in the v1 wire envelope."""
    return {"schema_version": 1, "project_id": project, "accounts": {email: declaration}}


def paper(path: str = "logo.png", logo: bytes = LOGO, color: str = "paper_ocean") -> dict[str, Any]:
    """Supply project or account theme settings and a staged asset digest."""
    return {"theme": {"name": "paper", "settings": {"color_scheme": color}},
            "logo": {"file": path, "sha256": hashlib.sha256(logo).hexdigest()}}


def resource(result: dict[str, Any], name: str, email: str = OWNER) -> dict[str, str]:
    """Return one already validated resource result."""
    return result["accounts"][email]["resources"][name]


def expect_error(report: dict[str, Any], resource_name: str, code: str, email: str | None = OWNER) -> None:
    """Require the expected sanitized refusal."""
    require({"account": email, "resource": resource_name, "code": code} in report["errors"],
            "missing packaged " + code + " report")


def owners_and_assets() -> tuple[dict[str, Any], dict[str, bytes]]:
    """Prepare owners who inherit, and an owner with a per-account override."""
    accounts = {
        f" {OWNER.upper()} ": account(USERNAME) | {"smtp": smtp(), "calendars": {"work": calendar()}},
        "inherit@example.net": account("studio-inherit") | {"calendars": {"work": calendar()}},
        "override@example.net": account("studio-override") | {
            "branding": paper("portrait.jpg", OTHER_LOGO, "paper_rose"), "calendars": {"work": calendar()}
        },
    }
    return {"schema_version": 1, "project_id": PROJECT, "accounts": accounts, "branding": paper()}, {
        "logo.png": LOGO, "portrait.jpg": OTHER_LOGO,
    }


def state(release: Release) -> dict[str, Any]:
    """Read identifiers and stored settings without exposing credential fields."""
    return json.loads(release.sql("""
SELECT json_build_object(
  'users', (SELECT json_agg(json_build_object('id',id,'email',email,'verified',verified_at IS NOT NULL,
                   'admin',is_admin,'provider',provider) ORDER BY id) FROM users),
  'claims', (SELECT json_agg(row_to_json(c) ORDER BY id) FROM provisioning_account_claims c),
  'profiles', (SELECT json_object_agg(u.email,json_build_object('id',p.id,'username',p.username,'theme',p.booking_theme,
                      'published',p.booking_page_published_at IS NOT NULL)) FROM profiles p JOIN users u ON u.id=p.user_id),
  'smtp', (SELECT json_object_agg(u.email,json_build_object('id',s.id,'revision',s.revision,'tested',s.tested_revision,
                  'enabled',s.enabled,'from_address',s.from_address,'from_name',s.from_name,
                  'credentials',s.password_encrypted IS NOT NULL AND s.username_encrypted IS NOT NULL))
             FROM user_sending_identities s JOIN users u ON u.id=s.user_id),
  'calendars', (SELECT json_agg(json_build_object('owner',u.email,'id',c.id,'key',c.managed_key,'paths',c.calendar_paths,
                       'default',c.default_booking_calendar_id,'entries',c.calendar_list,'active',c.is_active)
                       ORDER BY c.id) FROM calendar_integrations c JOIN users u ON u.id=c.user_id),
  'logos', (SELECT json_object_agg(p.username,json_build_object('path',t.installed_logo_path,'digest',t.logo_source_sha256,
                   'settings',t.settings,'profile_id',p.id,'booking_page',t.booking_page_id))
             FROM theme_customizations t JOIN profiles p ON p.id=t.profile_id WHERE installed_logo_path IS NOT NULL),
  'intro', (SELECT json_agg(json_build_object('owner',u.email,'id',m.id,'name',m.name,'duration',m.duration_minutes)
                    ORDER BY m.id) FROM meeting_types m JOIN users u ON u.id=m.user_id),
  'notice_jobs', (SELECT json_agg(json_build_object('id',id,'args',args) ORDER BY id)
                   FROM oban_jobs WHERE args->>'action'='send_custom_sender_changed')
)
"""))


def creation_and_noop(release: Release) -> None:
    """Prove preflight isolation, first application, and actual no-op reapply."""
    declaration, assets = owners_and_assets()
    require(release.sql("SELECT count(*) FROM users").strip() == b"0", "fixture is not an empty install")
    before = release.observe()
    preview = release.apply(declaration, "check", assets=assets)
    require(preview["accounts"][OWNER]["booking"]["page_published"] is None, "check fabricated page publication")
    require(resource(preview, "smtp") == {"status": "would_create", "verification": "deferred"},
            "SMTP check did not defer verification")
    require(resource(preview, "calendars.work") == {"status": "would_create", "verification": "deferred"},
            "DAV check did not defer verification")
    release.assert_no_effects(before, "initial check")

    report = release.apply(declaration, assets=assets)
    require(report["accounts"][OWNER]["booking"]["page_published"] is True, "account page did not publish")
    for key in ("account", "profile", "branding", "smtp", "calendars.work"):
        require(resource(report, key) == {"status": "created"}, "initial apply did not create " + key)
    first = state(release)
    require(len(first["users"]) == 3 and all(u["verified"] and not u["admin"] and u["provider"] in {"email", None}
                                             for u in first["users"]),
            "creation did not produce only verified ordinary users")
    require(len(first["intro"]) == 3 and all(m["duration"] == 30 and m["name"] == "Intro call" for m in first["intro"]),
            "native Intro call was not seeded exactly once per owner")
    identity = first["smtp"][OWNER]
    require(identity["enabled"] and identity["from_address"] == "bookings@example.net"
            and identity["revision"] == identity["tested"] and identity["credentials"], "incorrect SMTP identity")
    require(len(first["calendars"]) == 3, "incorrect managed calendar count")
    for row in first["calendars"]:
        require(row["key"] == "work" and set(row["paths"]) == {WORK, BUSY} and row["default"] == WORK and row["active"],
                "incorrect managed calendar default or selection")
        entries = {item["path"]: item for item in row["entries"]}
        require(entries[BUSY]["read_only"] and entries[BUSY]["selected"] and entries[BUSY]["blocks_availability"],
                "read-only availability selection was lost")
        require(not entries[WORK]["read_only"] and entries[WORK]["selected"], "writable calendar was not selected")
    require(release.stats()["smtp_messages"] == [OWNER] and release.stats()["smtp_accepted"] == 1,
            "SMTP verification did not send exactly once to the owner")
    require(len(first["logos"]) == 3 and len({row["path"] for row in first["logos"].values()}) == 3,
            "project branding did not install independent owner-scoped logos")
    for username, row in first["logos"].items():
        expected = OTHER_LOGO if username == "studio-override" else LOGO
        palette = "paper_rose" if username == "studio-override" else "paper_ocean"
        require(row["digest"] == hashlib.sha256(expected).hexdigest() and row["settings"]["color_scheme"] == palette
                and row["booking_page"] is None and row["path"].startswith(f"themes/{row['profile_id']}/3/images/"),
                "effective booking brand did not match declaration")
    redacted(json.dumps(first).encode())

    after = release.observe()
    require(after.database != before.database, "initial apply did not exercise the database probe")
    require(after.jobs > before.jobs, "initial apply did not exercise the enqueue probe")
    require(after.providers["dav_requests"] > before.providers["dav_requests"],
            "initial apply did not exercise the DAV request probe")
    require(after.uploads != before.uploads, "initial apply did not exercise the upload probe")
    after_reapply = release.apply(declaration, expected="unchanged", assets=assets)
    expected_accounts = {
        email: {"booking": {"page_published": True},
                "resources": {name: {"status": "unchanged"} for name in item["resources"]}}
        for email, item in report["accounts"].items()
    }
    require(after_reapply == {"schema_version": 1, "project_id": PROJECT, "mode": "apply", "ok": True,
                              "changed": False, "changes_may_have_occurred": False,
                              "accounts": expected_accounts, "errors": []}, "noncanonical no-op report")
    omitted = deepcopy(declaration)
    for attrs in omitted["accounts"].values():
        attrs["account"].pop("password_hash")
        candidates = [attrs["calendars"]["work"], attrs.get("smtp", {})]
        for provider in candidates:
            provider.pop("username", None)
            provider.pop("password", None)
    release.apply(omitted, "check", "unchanged", assets)
    release.apply(omitted, "apply", "unchanged", assets)
    release.assert_no_effects(after, "unchanged apply")
    require(state(release) == first, "unchanged apply changed stored account state")

    changes = manifest(OWNER, {
        "branding": paper(logo=OTHER_LOGO, color="paper_rose"),
        "smtp": {"from_name": "Proposed sender"},
        "calendars": {"work": {"password": BAD_DAV_PASSWORD}},
    })
    preview = release.apply(changes, "check", assets={"logo.png": OTHER_LOGO})
    require(resource(preview, "branding") == {"status": "would_update"}, "check missed a logo replacement")
    for key in ("smtp", "calendars.work"):
        require(resource(preview, key) == {"status": "would_update", "verification": "deferred"},
                f"check did not defer verification of changed {key} settings")
    release.assert_no_effects(after, "check of existing resources with changes")


def assert_login(release: Release, expected_admin: bool) -> None:
    """Verify native password login without passing the fixture value as an argument."""
    with release.stage(LOGIN.encode()) as path:
        admin = "true" if expected_admin else "false"
        expression = ('case Tymeslot.Auth.authenticate_user("owner@example.net", '
                      f'File.read!({json.dumps(path)}), ip: "127.0.0.1") do '
                      f'{{:ok, %{{is_admin: {admin}}}, _}} -> :ok; '
                      '_ -> raise "native password login or role check failed" end')
        outcome = release.rpc(expression)
    require(outcome.returncode == 0, "native password login or role check failed")


def preserve_native_state(release: Release) -> None:
    """Preserve a later admin role, the old hash, and an owner meeting edit."""
    assert_login(release, False)
    promoted = release.rpc(
        'case Tymeslot.Release.promote_admin("owner@example.net") do '
        '{:ok, _} -> :ok; _ -> raise "promotion failed" end'
    )
    require(promoted.returncode == 0, "native promotion did not succeed")
    release.sql("""
UPDATE meeting_types SET name = 'Owner edited intro'
WHERE user_id = (SELECT id FROM users WHERE email = 'owner@example.net');
""")
    before = state(release)["intro"]
    declaration = manifest(OWNER, {"account": {"password_hash": OTHER_HASH, "name": "Renamed Studio Owner"}})
    declaration["accounts"]["inherit@example.net"] = {"account": {"password_hash": OTHER_HASH}}
    release.apply(declaration)
    assert_login(release, True)
    require(state(release)["intro"] == before, "provisioning rewrote an existing owner's meeting choices")


def preserve_deleted_meeting(release: Release) -> None:
    """A published owner's deliberately deleted Intro call stays deleted."""
    release.sql("""DELETE FROM meeting_types WHERE user_id =
                   (SELECT id FROM users WHERE email = 'inherit@example.net')""")
    before = state(release)["intro"]
    report = release.apply(manifest("inherit@example.net", account("studio-inherit")), expected="unchanged")
    require(report["accounts"]["inherit@example.net"]["booking"]["page_published"] is True,
            "provisioning changed a sticky publication stamp")
    require(state(release)["intro"] == before, "provisioning recreated a deleted Intro call")


def local_refusals(release: Release) -> None:
    """Exercise handled parse, file safety, username and local-resource refusals."""
    before = release.observe()
    malformed = b'{"project_id":"studio","fixture":"' + PROVIDER_BODY.encode()
    with release.stage(malformed) as path:
        outcome = release.provision(path, "apply")
    require(outcome.returncode == 0, "malformed JSON did not return an exit-zero report")
    result = parse_report(outcome.stdout)
    require(result["project_id"] is None and result["accounts"] == {}, "untrusted manifest supplied a project ID")
    expect_error(result, "manifest", "invalid_manifest", None)
    require(decision(outcome.returncode, outcome.stdout, PROJECT, "apply") == "unknown", "null project ID correlated")

    for logo in (paper()["logo"] | {"file": "../logo.png"}, paper()["logo"] | {"sha256": "0" * 64}):
        item = manifest(OWNER, {}) | {"branding": paper() | {"logo": logo}}
        result = release.apply(item, expected="refused", assets={"logo.png": LOGO})
        expect_error(result, "branding", "invalid_logo")
    item = manifest(OWNER, {}) | {"branding": paper()}
    with release.stage(item, {"real.png": LOGO}) as path:
        parent = path.rsplit("/", 1)[0]
        command(release.app_exec("ln", "-s", "real.png", parent + "/logo.png"), "failed to stage symlink fixture")
        outcome = release.provision(path, "check")
        require(decision(outcome.returncode, outcome.stdout, PROJECT, "check") == "refused", "unsafe symlink accepted")
        expect_error(parse_report(outcome.stdout), "branding", "invalid_logo")

    item = manifest(OWNER, {"branding": {"theme": {"name": "paper", "settings": {"color_scheme": "invalid-fixture"}}}})
    expect_error(release.apply(item, expected="refused"), "branding", "unsupported_theme_option")
    overridden_brand = account("invalid-project-brand") | {
        "branding": paper(), "smtp": smtp(), "calendars": {"work": calendar()},
    }
    item = manifest("invalid-brand@example.net", overridden_brand) | {
        "branding": {"theme": {"name": "quill", "settings": {"font": "inter"}}},
    }
    for mode in ("check", "apply"):
        result = release.apply(item, mode, "refused", assets={"logo.png": LOGO})
        expect_error(result, "manifest", "unsupported_theme_option", None)
        require(result["accounts"] == {}, "invalid project settings reached account planning")
        release.assert_no_effects(before, "invalid project settings")

    item = manifest("another@example.net", account(USERNAME))
    expect_error(release.apply(item, expected="refused"), "profile", "username_conflict", "another@example.net")
    item = manifest("another@example.net", {})
    expect_error(release.apply(item, expected="refused"), "account", "initial_hash_required", "another@example.net")
    item = manifest(OWNER, {"calendars": {"duplicate": calendar()}})
    expect_error(release.apply(item, expected="refused"), "calendars.duplicate", "calendar_conflict")
    for mode in ("check", "apply"):
        item = manifest(OWNER, {"calendars": {"work": {"base_url": "https://dav.example.com:8443"}}})
        expect_error(release.apply(item, mode, "refused"), "calendars.work", "invalid_manifest")
    require(release.rpc("Application.put_env(:tymeslot, :custom_sender_enabled, false)").returncode == 0,
            "could not disable custom SMTP for local refusal")
    try:
        item = manifest(OWNER, {"smtp": {"from_name": "Test New Sender"}})
        expect_error(release.apply(item, expected="refused"), "smtp", "smtp_feature_disabled")
    finally:
        require(release.rpc("Application.put_env(:tymeslot, :custom_sender_enabled, true)").returncode == 0,
                "could not restore custom SMTP for fixture")

    # A release eval VM may see the file but has no running app. Invalid
    # options similarly never fall through to a default mutation mode.
    with release.stage(manifest(OWNER, {"account": {"name": "Invalid invocation"}})) as path:
        methods = [(provision_expr(path, "check"), "eval"),
                   (f"Tymeslot.Release.provision_users_file({json.dumps(path)}, check: nil)", "rpc")]
        for expression, verb in methods:
            outcome = release.rpc(expression, verb)
            require(decision(outcome.returncode, outcome.stdout, PROJECT, "check") == "unknown",
                    "invalid packaged invocation produced a trustworthy report")
        outcome = release.rpc("Tymeslot.Repo.transaction(fn -> " + provision_expr(path, "apply") + " end)")
        require(decision(outcome.returncode, outcome.stdout, PROJECT, "apply") == "refused",
                "apply ran inside an enclosing transaction")
        expect_error(parse_report(outcome.stdout), "manifest", "dependency_failed", None)
    release.assert_no_effects(before, "handled refusals")


def username_quota_refusal(release: Release) -> None:
    """Reject the entire manifest when one owner's username quota is exhausted."""
    owner = "inherit@example.net"
    other = "quota-blocked@example.net"
    user_id = int(release.sql("SELECT id FROM users WHERE email = 'inherit@example.net'"))
    result = release.rpc(f"""
      alias Tymeslot.Security.RateLimiter
      key = "user:{user_id}"
      for _ <- List.duplicate(:attempt, RateLimiter.remaining(:username_change, key)) do
        :ok = RateLimiter.check(:username_change, key)
      end
      0 = RateLimiter.remaining(:username_change, key)
    """)
    require(result.returncode == 0, "could not spend the fixture's username quota")

    item = manifest(owner, {"profile": {"username": "unused-booking-link"}})
    item["accounts"][other] = account("quota-blocked-host")
    before = release.observe()
    for mode in ("check", "apply"):
        report = release.apply(item, mode, "refused")
        expect_error(report, "profile", "username_rate_limited", owner)
        require(resource(report, "account", other)["status"] == "blocked",
                "exhausted username quota did not block the rest of the manifest")
        release.apply(manifest(owner, {"profile": {"username": "studio-inherit"}}), mode, "unchanged")
        release.assert_no_effects(before, "username quota refusal")


def claims_race(release: Release) -> None:
    """Require only one project to acquire the account under parallel RPC clients."""
    email = "race@example.net"
    projects = ("race-one", "race-two")
    # Different usernames isolate the claim race from username availability.
    first = manifest(email, account("claim-racer-one"), projects[0])
    second = manifest(email, account("claim-racer-two"), projects[1])
    with release.stage(first) as path_a, release.stage(second) as path_b, ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda p: release.provision(p, "apply"), (path_a, path_b)))
    outcomes = [decision(result.returncode, result.stdout, project, "apply")
                for result, project in zip(results, projects)]
    require(sorted(outcomes) == ["changed", "refused"], "opposing claims did not elect one durable winner")
    loser = parse_report(results[outcomes.index("refused")].stdout)
    expect_error(loser, "account", "account_claim_conflict", email)
    owners = [claim for claim in state(release)["claims"] if claim["email"] == email]
    require(len(owners) == 1 and owners[0]["project_id"] == projects[outcomes.index("changed")],
            "claim winner differs from durable owner")


def partial_retry(release: Release) -> None:
    """Prove one successful SMTP save survives a DAV refusal and retries skip it."""
    email = "partial@example.net"
    item = manifest(email, account("studio-partial") | {"smtp": smtp(), "calendars": {"work": calendar(BAD_DAV_PASSWORD)}})
    previous_level = release.rpc("Logger.configure(level: :debug)")
    require(previous_level.returncode == 0, "could not enable dedicated debug diagnostics case")
    try:
        release.stats(dav_status=418)
        result = release.apply(item, expected="partial")
        expect_error(result, "calendars.work", "calendar_test_failed", email)
        require(resource(result, "smtp", email) == {"status": "created"}, "partial result lost known SMTP commit")
    finally:
        release.stats(dav_status=401)
        require(release.rpc("Logger.configure(level: :info)").returncode == 0, "could not restore normal logger level")
    partial_state = state(release)
    partial_stats = release.stats()
    item["accounts"][email]["calendars"]["work"]["password"] = DAV_PASSWORD
    retried = release.apply(item)
    require(resource(retried, "smtp", email) == {"status": "unchanged"}, "retry rewrote SMTP")
    require(resource(retried, "calendars.work", email) == {"status": "created"}, "retry did not create pending calendar")
    new_stats = release.stats()
    require(new_stats["smtp_messages"] == partial_stats["smtp_messages"]
            and new_stats["smtp_connections"] == partial_stats["smtp_connections"]
            and new_stats["dav_requests"] > partial_stats["dav_requests"]
            and state(release)["smtp"][email] == partial_state["smtp"][email], "retry did not isolate pending verification")


def calendar_reauthentication(release: Release) -> None:
    """Surface persisted CalDAV reauthentication state over the v1 wire protocol."""
    email = "partial@example.net"
    release.sql("""
UPDATE calendar_integrations SET needs_reauth = true
WHERE managed_key = 'work' AND user_id = (SELECT id FROM users WHERE email = 'partial@example.net')
""")
    item = manifest(email, {"calendars": {"work": calendar()}})
    before = release.observe()

    for mode in ("check", "apply"):
        report = release.apply(item, mode, "refused")
        expect_error(report, "calendars.work", "calendar_reauth_required", email)
        release.assert_no_effects(before, "flagged calendar refusal")

    pause = manifest(email, {"calendars": {"work": {"enabled": False}}})
    release.apply(pause)
    require(release.stats() == before.providers, "pausing a flagged calendar contacted the provider")
    require(release.sql("""
SELECT needs_reauth AND NOT is_active FROM calendar_integrations
WHERE managed_key = 'work' AND user_id = (SELECT id FROM users WHERE email = 'partial@example.net')
""").strip() == b"t", "pause did not retain the reauthentication flag")


def smtp_failure_and_policy(release: Release) -> None:
    """Distinguish production policy, refusal and an ambiguous DATA response."""
    item = manifest(OWNER, {"smtp": {"from_name": "Test New Sender"}})
    before = state(release)["smtp"][OWNER]
    prior = release.stats()
    require(release.rpc("Application.delete_env(:tymeslot, :custom_sender_destination_module)").returncode == 0,
            "could not enable production SMTP resolver")
    try:
        result = release.apply(item, expected="refused")
        expect_error(result, "smtp", "smtp_test_failed")
        require(release.stats()["smtp_connections"] == prior["smtp_connections"], "production SMTP allowed a private destination")
    finally:
        reset = "Application.put_env(:tymeslot, :custom_sender_destination_module, TymeslotRpcFixtureDestination)"
        require(release.rpc(reset).returncode == 0, "could not restore fixture SMTP resolver")
    release.stats(smtp_mode="reject")
    expect_error(release.apply(item, expected="refused"), "smtp", "smtp_test_failed")
    release.stats(smtp_mode="close")
    result = release.apply(item, expected="uncertain")
    expect_error(result, "smtp", "outcome_unknown")
    require(not result["changed"] and state(release)["smtp"][OWNER] == before,
            "a refused or uncertain test replaced working SMTP")
    release.stats(smtp_mode="accept")

    prior = release.stats()
    private_calendar = manifest(OWNER, {"calendars": {"private": calendar() | {"base_url": "https://127.0.0.1"}}})
    require(release.rpc("Application.put_env(:tymeslot, :allow_private_ips_for_calendar, false)").returncode == 0,
            "could not enable production DAV policy")
    try:
        result = release.apply(private_calendar, expected="refused")
        expect_error(result, "calendars.private", "invalid_manifest")
        require(release.stats()["dav_requests"] == prior["dav_requests"], "production DAV allowed a private endpoint")
    finally:
        require(release.rpc("Application.put_env(:tymeslot, :allow_private_ips_for_calendar, true)").returncode == 0,
                "could not restore private DAV fixture policy")


def until(predicate: Any, reason: str) -> None:
    """Wait for deterministic fixture progress under a bounded deadline."""
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.1)
    raise Failure(reason)


def concurrent_edit(release: Release) -> None:
    """A sender edit during the external test wins over that verified candidate."""
    item = manifest(OWNER, {"smtp": {"from_name": "Stale candidate"}})
    prior = len(release.stats(smtp_mode="hold")["smtp_messages"])
    with release.stage(item) as path, ThreadPoolExecutor(max_workers=1) as pool:
        future = pool.submit(release.provision, path, "apply")
        try:
            until(lambda: len(release.stats()["smtp_messages"]) > prior, "fixture did not see pending SMTP DATA")
            release.sql("""
UPDATE user_sending_identities SET from_name = 'Owner edited sender', revision = revision + 1,
       tested_revision = revision + 1 WHERE user_id = (SELECT id FROM users WHERE email = 'owner@example.net');
""")
        finally:
            release.stats(smtp_mode="accept")
        result = future.result()
    require(decision(result.returncode, result.stdout, PROJECT, "apply") == "refused", "stale SMTP edit did not refuse")
    expect_error(parse_report(result.stdout), "smtp", "concurrent_change")
    require(state(release)["smtp"][OWNER]["from_name"] == "Owner edited sender", "stale provisioning overwrote owner edit")


def interrupt_rpc_client(release: Release) -> None:
    """A killed RPC client leaves no completion record even after a durable write."""
    email = "interrupted@example.net"
    item = manifest(email, account("studio-interrupted") | {"smtp": smtp()})
    prior = len(release.stats(smtp_mode="hold")["smtp_messages"])
    with release.stage(item) as path:
        with subprocess.Popen(release.rpc_cmd(provision_expr(path, "apply")), stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as client:
            try:
                until(lambda: len(release.stats()["smtp_messages"]) > prior, "interrupted RPC did not reach provider")
                require(email in state(release)["profiles"], "interruption did not follow a durable identity commit")
            finally:
                client.kill()
                stdout, stderr = client.communicate(timeout=10)
                release.stats(smtp_mode="accept")
        redacted(stdout, stderr)
        require(decision(client.returncode, stdout, PROJECT, "apply") == "unknown", "killed client reported success")

        def finished() -> bool:
            identity = (state(release)["smtp"] or {}).get(email, {})
            return identity.get("enabled") is True and identity["tested"] == identity["revision"]

        until(finished, "running node did not finish interrupted apply")
    release.apply(item, "check", "unchanged")


def caller_fixtures() -> None:
    """Exercise caller classifications including corrupted and mismatched completions."""
    report = {"schema_version": 1, "project_id": PROJECT, "mode": "apply", "ok": True, "changed": False,
              "changes_may_have_occurred": False, "errors": [], "accounts": {
                  OWNER: {"booking": {"page_published": True}, "resources": {
                      "account": {"status": "unchanged"}, "profile": {"status": "unchanged"}
                  }}
              }}

    def line(value: dict[str, Any]) -> bytes:
        return json.dumps(value).encode() + b"\n"

    wire = line(report)
    require(decision(0, wire, PROJECT, "apply") == "unchanged", "valid no-op caller fixture rejected")
    failures = [(12, wire), (0, wire[:-6]), (0, wire + wire), (0, b""), (0, wire[:-1]), (0, b"\xff\n")]
    for field, value in (("schema_version", True), ("schema_version", 2), ("mode", "check"),
                         ("project_id", None), ("project_id", "wrong-project"), ("changed", True)):
        failures.append((0, line(report | {field: value})))
    require(all(decision(code, output, PROJECT, "apply") == "unknown" for code, output in failures),
            "caller accepted an untrustworthy report")


def browser_and_brand_isolation(release: Release) -> None:
    """Check production embed policy and rendered, served logos on the shared host."""
    other = manifest("separate@example.net", account("separate-owner") | {"calendars": {"work": calendar()}}, "second-project")
    other["branding"] = paper(color="paper_forest")
    release.apply(other, assets={"logo.png": LOGO})
    logos = state(release)["logos"]
    require(logos["separate-owner"]["settings"]["color_scheme"] == "paper_forest" and
            len({row["path"] for row in logos.values()}) == 4, "branding was not isolated to each owner")
    before_browser = release.stats()["dav_methods"].get("REPORT", 0)
    for username in (USERNAME, "studio-inherit", "studio-override", "separate-owner"):
        logo = "/uploads/" + logos[username]["path"]
        with urllib.request.urlopen(f"{release.base_url}/{username}", timeout=10) as response:
            require(published_policy(response.headers).count("https://" + ALLOWED) == 1, "allowed host is absent from CSP")
            require("https://denied.example.net" not in published_policy(response.headers), "disallowed host is present in CSP")
            require(logo.encode() in response.read(), "public page omitted its scoped logo")
        with urllib.request.urlopen(release.base_url + logo, timeout=10) as response:
            require(response.headers.get_content_type().startswith("image/") and bool(response.read()),
                    "scoped logo is not served")
        accents = {"studio-override": "#be123c", "separate-owner": "#047857"}
        browser("allowed", username, logo, accent=accents.get(username, "#075985"))
    if os.environ.get("RPC_BROWSER") == "1":
        require(release.stats()["dav_methods"].get("REPORT", 0) > before_browser,
                "connected booking popups did not exercise the DAV request probe")
        reconcile_dashboard_palette(release, "/uploads/" + logos[USERNAME]["path"])
    browser("denied", USERNAME)
    release.apply(manifest(OWNER, {"profile": {"allowed_embed_domains": []}}))
    with urllib.request.urlopen(f"{release.base_url}/{USERNAME}", timeout=10) as response:
        require(published_policy(response.headers) == "'none'", "cleared embed list still permits framing")
    browser("denied", USERNAME, origin="https://" + ALLOWED)


def reconcile_dashboard_palette(release: Release, logo: str) -> None:
    """Verify a dashboard custom palette is replaced on the live booking page."""
    release.sql("UPDATE users SET onboarding_completed_at = now() WHERE email = 'owner@example.net'")
    browser("dashboard-seed", USERNAME)
    settings = state(release)["logos"][USERNAME]["settings"]
    require(settings.get("custom_palette_seed") == "#06b6d4", "dashboard did not save its custom seed")
    browser("allowed", USERNAME, logo, accent="#047a8f")

    item = manifest(OWNER, {"branding": {"theme": {"settings": {"color_scheme": "paper_ocean"}}}})
    before = release.observe()
    require(resource(release.apply(item, "check"), "branding")["status"] == "would_update",
            "check did not predict replacing the dashboard palette")
    release.assert_no_effects(before, "palette check")
    require(resource(release.apply(item), "branding")["status"] == "updated", "apply did not replace the palette")
    saved = state(release)["logos"][USERNAME]
    require("custom_palette_seed" not in saved["settings"] and saved["settings"]["color_scheme"] == "paper_ocean",
            "the saved custom palette still overrides the named scheme")
    browser("allowed", USERNAME, logo, accent="#075985")

    before = release.observe()
    release.apply(item, "check", "unchanged")
    release.apply(item, "apply", "unchanged")
    release.assert_no_effects(before, "repeated palette reconciliation")
    require(state(release)["logos"][USERNAME] == saved, "repeated palette reconciliation changed the saved brand")
    browser("allowed", USERNAME, logo, accent="#075985")


def published_policy(headers: Any) -> str:
    """Extract the production frame-ancestors directive."""
    for directive in headers.get("content-security-policy", "").split(";"):
        if directive.strip().startswith("frame-ancestors "):
            return directive.strip().removeprefix("frame-ancestors ")
    return ""


def browser(mode: str, username: str, logo: str | None = None, origin: str | None = None,
            accent: str | None = None) -> None:
    """Run the browser fixture when enabled by the release gate."""
    if os.environ.get("RPC_BROWSER") == "1":
        env = os.environ | ({"RPC_EMBED_ORIGIN": origin} if origin else {})
        if mode == "dashboard-seed":
            env |= {"RPC_BROWSER_OWNER": OWNER, "RPC_BROWSER_PASSWORD": LOGIN}
        args = ["node", str(ROOT / "scripts/provisioning_rpc/browser.cjs"), mode, username]
        if logo:
            args.append(logo)
            if accent:
                args.extend(["paper", accent])
        result = subprocess.run(args, capture_output=True, timeout=45, env=env, check=False)
        redacted(result.stdout, result.stderr)
        require(result.returncode == 0, "browser " + mode + " assertion failed for " + username)


def logs_and_payloads(release: Release) -> None:
    """Scan both release log streams and all queued job arguments."""
    for container in (release.app, release.db, release.fixture):
        log = run(["docker", "logs", container])
        require(log.returncode == 0, "container log collection failed")
        redacted(log.stdout, log.stderr)
    redacted(release.sql("SELECT coalesce(json_agg(args)::text,'[]') FROM oban_jobs"))


def persisted_logo(release: Release) -> tuple[str, str]:
    """Fingerprint the served logo after its native metadata-stripping pipeline."""
    path = "/uploads/" + state(release)["logos"][USERNAME]["path"]
    with urllib.request.urlopen(release.base_url + path, timeout=10) as response:
        return path, hashlib.sha256(response.read()).hexdigest()


def verify_persistence(release: Release) -> None:
    """Verify native replacement kept the booking page and decryptable credentials."""
    logo, digest = persisted_logo(release)
    expected_logo = json.loads((Path(os.environ["RPC_STAGE"]) / "logo.json").read_bytes())
    require([logo, digest] == expected_logo, "native restart changed the uploaded brand")
    with urllib.request.urlopen(release.base_url + "/embed.js", timeout=10) as response:
        require(b"TymeslotBooking" in response.read(), "compiled embed asset is missing")
    browser("direct", USERNAME, logo, accent="#075985")
    assert_login(release, True)

    expected = json.dumps({"smtp": SMTP_PASSWORD, "dav": DAV_PASSWORD}).encode()
    with release.stage(expected) as path:
        result = release.rpc(f'''
          expected = File.read!({json.dumps(path)}) |> Jason.decode!()
          {{:ok, user}} = Tymeslot.Auth.UserQueries.get_user_by_email({json.dumps(OWNER)})
          sender = Tymeslot.EmailSending.SendingIdentityQueries.get_for_user(user.id)
          {{:ok, smtp}} = Tymeslot.EmailSending.SendingIdentitySchema.decrypt_credential(sender, :password)
          calendar = Tymeslot.Integrations.Calendar.CalendarIntegrationQueries.list_all_for_user_encrypted(user.id)
            |> Enum.find(&(&1.managed_key == "work"))
            |> Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.decrypt_credentials()
          unless smtp == expected["smtp"] and calendar.password == expected["dav"], do: raise("credential mismatch")
        ''')
    require(result.returncode == 0, "native restart did not preserve decryptable credentials")
    release.apply(manifest(OWNER, {"profile": {"username": USERNAME}}), "check", "unchanged")
    release.apply(manifest(OWNER, {"profile": {"username": USERNAME}}), "apply", "unchanged")
    logs_and_payloads(release)
    print("passed native_persistent_state", flush=True)


def provision_event_feeds(release: Release) -> None:
    """Exercise the packaged RPC, native feed sync, and CalDAV destination together."""
    email = "feeds@example.net"
    feeds = {
        name: {"provider": "ics_url", "name": name.title(), "enabled": True,
               "subscription_url": f"https://dav.example.com/feeds/{name}.ics?token={FEED_TOKEN}"}
        for name in ("personal", "team")
    }
    declaration = manifest(email, account("feed-owner") | {
        "calendars": feeds | {"work": calendar() | {"calendar_paths": [WORK]}},
    })

    before = release.observe()
    checked = release.apply(declaration, "check")
    require(resource(checked, "calendars.personal", email) ==
            {"status": "would_create", "verification": "deferred"}, "check did not defer subscription")
    release.assert_no_effects(before, "feed check")

    applied = release.apply(declaration)
    for key in feeds:
        require(resource(applied, f"calendars.{key}", email) == {"status": "created"}, "subscription not created")

    put_before = release.stats()["dav_methods"].get("PUT", 0)
    result = release.rpc(f'''
    {{:ok, owner}} = Tymeslot.Auth.UserQueries.get_user_by_email({json.dumps(email)})
    # The acceptance harness pauses Oban to keep side-effect measurements
    # stable. Run the exact jobs enqueued by provisioning on the release node.
    jobs = Oban.Job |> Tymeslot.Repo.all() |> Enum.filter(&(&1.worker == "Tymeslot.Workers.SyncIcsCalendarWorker"))
    2 = length(jobs)
    for job <- jobs, do: :ok = Tymeslot.Workers.SyncIcsCalendarWorker.perform(job)
    target = Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver.resolve(owner.id)
    today = Date.utc_today()
    {{:ok, events}} = Tymeslot.Integrations.Calendar.Runtime.EventFetcher.get_events_for_range_fresh(owner.id, today, Date.add(today, 1))
    busy = for event <- events, Tymeslot.Integrations.Calendar.CalendarEvent.blocking?(event), do: event.uid
    {{:ok, start_time}} = DateTime.new(Date.add(today, 1), ~T[14:00:00], "Etc/UTC")
    {{:ok, _event}} = Tymeslot.Integrations.Calendar.Runtime.Operations.create_event(%{{
      summary: "RPC booking destination test", start_time: start_time, end_time: DateTime.add(start_time, 30, :minute)
    }}, owner.id)
    IO.puts("RPC_FEEDS_RESULT " <> JSON.encode!(%{{target: target.provider, destination: target.default_booking_calendar_id, busy: busy}}))
    ''')
    require(result.returncode == 0, "could not read synced availability")
    expected_uids = {"rpc-feed-personal@example.net", "rpc-feed-team@example.net"}
    prefix = b"RPC_FEEDS_RESULT "
    result_lines = [line.removeprefix(prefix) for line in result.stdout.splitlines() if line.startswith(prefix)]
    require(len(result_lines) == 1, "feed availability report was missing")
    ready = json.loads(result_lines[0])
    require(ready["target"] == "caldav" and ready["destination"] == WORK, "subscription replaced booking destination")
    require(expected_uids <= set(ready["busy"]), "one or more subscribed events did not block availability")
    require(release.stats()["dav_methods"].get("PUT", 0) == put_before + 1, "booking did not write to DAV")

    before = release.observe()
    unchanged = release.apply(declaration, "apply", "unchanged")
    for key in feeds:
        require(resource(unchanged, f"calendars.{key}", email) == {"status": "unchanged"}, "feed was rewritten")
    release.assert_no_effects(before, "unchanged feed apply")


def provision_email_branding(release: Release) -> None:
    """Verify project email brands through the packaged RPC and organizer lookup."""
    logo = paper()["logo"]
    email_brand = {"name": "Studio Mail", "accent_color": "#2563EB", "logo": logo}
    declaration = manifest(OWNER, {}) | {"branding": {"email": email_brand}}
    first_owner = "inherit@example.net"
    declaration["accounts"][first_owner] = {}
    assets = {"logo.png": LOGO}

    before = release.observe()
    checked = release.apply(declaration, "check", assets=assets)
    require(resource(checked, "email_branding", first_owner) == {"status": "would_create"},
            "check did not predict a shared email brand")
    release.assert_no_effects(before, "email branding check")

    applied = release.apply(declaration, assets=assets)
    require(resource(applied, "email_branding", first_owner) == {"status": "created"},
            "apply did not create an email brand")
    require(set(applied["accounts"][OWNER]["resources"]) == {"account", "profile"},
            "email-only branding altered the booking brand or duplicated the shared outcome")
    created = release.observe()
    require(created.database == before.database | {"provisioning_email_brands INSERT": 1},
            "brand-only apply did not insert exactly one shared row")
    require((created.jobs, created.providers, created.uploads) == (before.jobs, before.providers, before.uploads),
            "brand-only apply enqueued work, contacted a provider, or wrote to uploads")

    unchanged = release.apply(declaration, expected="unchanged", assets=assets)
    require(resource(unchanged, "email_branding", first_owner) == {"status": "unchanged"},
            "identical staged logo did not converge")
    release.apply(manifest(OWNER, {}), expected="unchanged")
    release.assert_no_effects(created, "unchanged email branding apply")

    renamed = manifest(OWNER, {}) | {"branding": {"email": {"name": "Updated Studio Mail"}}}
    require(resource(release.apply(renamed), "email_branding") == {"status": "updated"},
            "partial email branding update did not persist")
    other_owner = "separate@example.net"
    other = manifest(other_owner, {}, "second-project") | {"branding": {"email": {"name": "Separate Mail"}}}
    require(resource(release.apply(other), "email_branding", other_owner) == {"status": "created"},
            "second project did not receive its own email brand")

    rows = json.loads(release.sql("""
SELECT json_object_agg(project_id, json_build_object(
  'name', name, 'accent', accent_color, 'source', logo_sha256,
  'png', encode(substring(logo_bytes from 1 for 8), 'hex') = '89504e470d0a1a0a'
)) FROM provisioning_email_brands;
"""))
    require(rows == {
        PROJECT: {"name": "Updated Studio Mail", "accent": "#2563eb", "source": logo["sha256"], "png": True},
        "second-project": {"name": "Separate Mail", "accent": None, "source": None, "png": None},
    }, "email brands leaked across projects or omitted values were replaced")

    looked_up = release.rpc(f'''
    lookup = fn email ->
      {{:ok, owner}} = Tymeslot.Auth.UserQueries.get_user_by_email(email)
      brand = Tymeslot.Provisioning.EmailBranding.for_organizer(owner.id)
      {{brand.name, brand.accent_color, is_binary(brand.logo_bytes)}}
    end
    {{"Updated Studio Mail", "#2563eb", true}} = lookup.({json.dumps(OWNER)})
    {{"Updated Studio Mail", "#2563eb", true}} = lookup.({json.dumps(first_owner)})
    {{"Separate Mail", nil, false}} = lookup.({json.dumps(other_owner)})
    ''')
    require(looked_up.returncode == 0, "organizer lookup returned the wrong project brand")
    verify_email_brand_confirmation(release, first_owner)

    before_refusal = release.observe()
    invalid_logos = (logo | {"file": "../logo.png"}, logo | {"sha256": "0" * 64})
    for invalid_logo in invalid_logos:
        invalid = manifest(OWNER, {"account": {"name": "Must not be written"}}) | {
            "branding": {"email": {"logo": invalid_logo}},
        }
        for mode in ("check", "apply"):
            expect_error(release.apply(invalid, mode, "refused", assets), "manifest", "invalid_logo", None)
    hijack = manifest(other_owner, {}) | {"branding": {"email": {"name": "Must not be written"}}}
    expect_error(release.apply(hijack, expected="refused"), "account", "account_claim_conflict", other_owner)
    release.assert_no_effects(before_refusal, "email branding refusals")


def verify_email_brand_confirmation(release: Release, owner_email: str) -> None:
    """Capture the packaged confirmation in the disposable platform mail adapter."""
    result = release.rpc(f'''
    alias Tymeslot.Emails.{{AppointmentBuilder, Delivery, EmailService}}
    alias Tymeslot.Meetings.MeetingSchema

    {{:ok, owner}} = Tymeslot.Auth.UserQueries.get_user_by_email({json.dumps(owner_email)})
    details = AppointmentBuilder.from_meeting(%MeetingSchema{{
      uid: "rpc-email-brand-meeting", calendar_uid: "rpc-email-brand@example.net",
      title: "Intro call", meeting_type: "Intro call", duration: 30,
      start_time: ~U[2030-01-15 14:00:00Z], end_time: ~U[2030-01-15 14:30:00Z],
      organizer_user_id: owner.id, organizer_name: owner.name, organizer_email: owner.email,
      attendee_name: "Fixture Booker", attendee_email: "booker@example.net", attendee_timezone: "Etc/UTC"
    }})
    {{:ok, _response}} = Delivery.allow_outside_job(fn ->
      EmailService.send_appointment_confirmation_to_attendee(details.attendee_email, details)
    end)
    receive do
      {{:email, email}} ->
        project_logo = Tymeslot.Provisioning.EmailBranding.for_organizer(owner.id).logo_bytes
        true = email.html_body =~ ~s(alt="Updated Studio Mail")
        true = email.html_body =~ ~r/>\\s*Updated Studio Mail\\s*</
        true = email.html_body =~ ~r/border-top:\\s*3px solid #2563eb/
        false = email.html_body =~ "Separate Mail"
        true = Enum.any?(email.attachments, &(&1.type == :inline and &1.data == project_logo))
    after
      0 -> raise "confirmation missing from test adapter"
    end
    ''')
    require(result.returncode == 0, "packaged confirmation omitted the resolved email brand")


def provision_availability(release: Release) -> None:
    """Reconcile default hours and policy through the release without touching other schedules."""
    email = "availability@example.net"
    first = account("studio-availability")
    first["profile"]["timezone"] = "Europe/Madrid"
    first["availability"] = {"weekly": {"friday": ["10:00-14:00"]}}
    declaration = manifest(email, first)

    before = release.observe()
    checked = release.apply(declaration, "check")
    require(resource(checked, "availability", email) == {"status": "would_create"},
            "check did not predict the new account's custom hours")
    release.assert_no_effects(before, "new availability check")
    applied = release.apply(declaration)
    require(resource(applied, "availability", email) == {"status": "created"},
            "apply did not report the new account's custom hours")

    fixtures = release.rpc(f'''
    alias Tymeslot.Availability.{{AvailabilityOverrideQueries, Schedules}}
    alias Tymeslot.{{Profiles, Auth.UserQueries}}

    {{:ok, owner}} = UserQueries.get_user_by_email({json.dumps(email)})
    profile = Profiles.get_profile(owner.id)
    schedule = Schedules.get_default(profile.id)
    {{:ok, _other}} = Schedules.create(profile.id, %{{name: "Additional schedule"}})
    {{:ok, _override}} = AvailabilityOverrideQueries.create_override(%{{
      schedule_id: schedule.id, date: ~D[2030-07-08], override_type: :unavailable
    }})
    ''')
    require(fixtures.returncode == 0, "could not prepare an additional schedule and date override")
    meetings = state(release)["intro"]
    require(any(meeting["owner"] == email and meeting["duration"] == 30 for meeting in meetings),
            "new account did not get its native meeting type")

    before = release.observe()
    update = manifest(email, {"availability": {
        "weekly": {"monday": ["14:00-17:00", "09:00-13:00"], "tuesday": []},
        "buffer_before_minutes": 5, "min_advance_hours": 7, "advance_booking_days": 60,
    }})
    checked = release.apply(update, "check")
    require(resource(checked, "availability", email) == {"status": "would_update"},
            "check did not predict changed weekly hours and policy")
    release.assert_no_effects(before, "availability update check")

    applied = release.apply(update)
    require(resource(applied, "availability", email) == {"status": "updated"},
            "apply did not update existing availability")
    after_apply = release.observe()
    writes = {operation for operation, count in after_apply.database.items()
              if count != before.database.get(operation)}
    require(writes == {"weekly_availability UPDATE", "availability_breaks INSERT",
                       "availability_schedules UPDATE"}, "availability touched unrelated tables")
    require((after_apply.jobs, after_apply.providers, after_apply.uploads) ==
            (before.jobs, before.providers, before.uploads), "availability apply had external effects")
    require(state(release)["intro"] == meetings, "availability apply changed meeting types")
    verify_provisioned_availability(release, email)

    update["accounts"][email]["availability"]["weekly"]["monday"].reverse()
    for mode in ("check", "apply"):
        unchanged = release.apply(update, mode, "unchanged")
        require(resource(unchanged, "availability", email) == {"status": "unchanged"},
                "reordered intervals did not converge")
        release.assert_no_effects(after_apply, f"availability {mode} reapply")

    invalid_values = (
        {"weekly": {"monday": ["09:00-14:00", "13:00-17:00"]}},
        {"weekly": {"monday": ["17:00-09:00"]}},
        {"weekly": {"monday": ["9:00-17:00"]}},
        {"buffer_after_minutes": 121},
    )
    for values in invalid_values:
        invalid = manifest(email, {"availability": values, "account": {"name": "Must not be written"}})
        for mode in ("check", "apply"):
            expect_error(release.apply(invalid, mode, "refused"), "availability", "invalid_manifest", email)
    malformed = manifest(email, {"availability": {"weekly": {"monday": "09:00-17:00"}}})
    expect_error(release.apply(malformed, "check", "refused"), "manifest", "invalid_manifest", None)
    release.assert_no_effects(after_apply, "availability refusals")


def verify_provisioned_availability(release: Release, email: str) -> None:
    """Read the persisted default through Tymeslot's native slot grid."""
    result = release.rpc(f'''
    alias Tymeslot.Availability.{{Schedules, SlotGrid, WeeklySchedule}}
    alias Tymeslot.{{Profiles, Auth.UserQueries}}

    {{:ok, owner}} = UserQueries.get_user_by_email({json.dumps(email)})
    profile = Profiles.get_profile(owner.id)
    "Europe/Madrid" = Profiles.timezone(profile)
    default = Schedules.get_default(profile.id)
    %{{buffer_before_minutes: 5, buffer_after_minutes: 15, min_advance_hours: 7,
      advance_booking_days: 60}} = default
    %{{start_time: ~T[10:00:00], end_time: ~T[14:00:00], breaks: []}} =
      WeeklySchedule.get_day_availability(default.id, 5)

    starts = fn schedule, date ->
      config = %{{schedule_id: schedule.id, slot_interval_minutes: 30}}
      {{:ok, slots}} = SlotGrid.starts_for_date(date, 30, Profiles.timezone(profile), "Etc/UTC", config)
      Enum.map(slots, &DateTime.to_time/1)
    end
    [~T[07:00:00], ~T[07:30:00], ~T[08:00:00], ~T[08:30:00], ~T[09:00:00], ~T[09:30:00],
     ~T[10:00:00], ~T[10:30:00], ~T[12:00:00], ~T[12:30:00], ~T[13:00:00], ~T[13:30:00],
     ~T[14:00:00], ~T[14:30:00]] = starts.(default, ~D[2030-07-01])
    [] = starts.(default, ~D[2030-07-02])
    [] = starts.(default, ~D[2030-07-08])
    [additional] = Enum.reject(Schedules.list_for_profile(profile.id), & &1.is_default)
    %{{buffer_before_minutes: 15, min_advance_hours: 3, advance_booking_days: 90}} = additional
    true = ~T[11:00:00] in starts.(additional, ~D[2030-07-01])
    true = ~T[07:00:00] in starts.(additional, ~D[2030-07-02])
    ''')
    require(result.returncode == 0, "native slot grid or preserved schedule data did not match provisioning")


def main() -> None:
    """Run the gates in order, keeping read-only measurements ahead of UI activity."""
    release = Release(*(os.environ[name] for name in ("RPC_APP", "RPC_DB", "RPC_FIXTURE", "RPC_BASE_URL")),
                      working_directory=os.environ.get("RPC_APP_WORKDIR", "/app"),
                      cli=os.environ.get("RPC_APP_CLI", "bin/tymeslot"),
                      data_directory=os.environ.get("RPC_APP_DATA_DIR", "/app/data"))
    if sys.argv[1:] == ["--verify-stopped-logs"]:
        logs_and_payloads(release)
        return
    if sys.argv[1:] == ["--verify-persistence"]:
        verify_persistence(release)
        return
    install_write_probe(release)
    caller_fixtures()
    steps = (creation_and_noop, preserve_native_state, local_refusals, username_quota_refusal,
             claims_race, partial_retry, calendar_reauthentication, smtp_failure_and_policy, concurrent_edit,
             interrupt_rpc_client, browser_and_brand_isolation, preserve_deleted_meeting, provision_event_feeds,
             provision_email_branding, provision_availability,
             logs_and_payloads)
    for step in steps:
        name = step.__name__
        try:
            step(release)
        except Failure as error:
            raise Failure(f"{name}: {error}") from None
        except Exception as error:
            # Python exception text may quote generated commands, raw report
            # bytes, request bodies, or SQL results.
            raise Failure(f"{name}: unexpected {type(error).__name__}") from None
        print(f"passed {name}", flush=True)
    if release.cli != "bin/tymeslot":
        (Path(os.environ["RPC_STAGE"]) / "logo.json").write_text(json.dumps(persisted_logo(release)), encoding="utf-8")


if __name__ == "__main__":
    try:
        main()
    except Failure as error:
        print(f"provisioning RPC gate failed: {error}", file=sys.stderr)
        sys.exit(1)
    except Exception as error:
        print(f"provisioning RPC gate failed during setup: {type(error).__name__}", file=sys.stderr)
        sys.exit(1)
