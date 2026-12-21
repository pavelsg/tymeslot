"""Disposable SMTP STARTTLS and HTTPS CalDAV fixtures for the packaged RPC test."""

import argparse
import base64
import binascii
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import socketserver
import ssl
from threading import Condition, Thread
from xml.sax.saxutils import escape

SMTP_LOGIN = b"provision-rpc-smtp-user"
SMTP_PASSWORD = b"provision-rpc-smtp-secret"
DAV_LOGIN = "provision-rpc-dav-user"
DAV_PASSWORD = "provision-rpc-dav-secret"
DAV_PRINCIPAL = "/principals/owner/"
DAV_HOME = "/calendars/owner/"
PROVIDER_CANARY = b"provision-rpc-provider-body-canary"
FEED_TOKEN = "provision-rpc-feed-token-canary"


class State:
    """Stores safe counters and controls shared by the fixture endpoints."""

    def __init__(self):
        """Starts with successful SMTP and the fixture DAV password."""
        self.changed = Condition()
        self.smtp_mode = "accept"
        self.dav_password = DAV_PASSWORD
        self.dav_status = 401
        self.smtp_connections = 0
        self.smtp_auth = 0
        self.smtp_messages = []
        self.smtp_accepted = 0
        self.dav_methods = {}
        self.feed_requests = 0

    def snapshot(self):
        """Returns counters without including submitted credentials or bodies."""
        with self.changed:
            return {
                "smtp_connections": self.smtp_connections,
                "smtp_auth": self.smtp_auth,
                "smtp_messages": self.smtp_messages.copy(),
                "smtp_accepted": self.smtp_accepted,
                "dav_requests": sum(self.dav_methods.values()),
                "dav_methods": self.dav_methods.copy(),
                "feed_requests": self.feed_requests,
            }

    def apply(self, options):
        """Sets verification outcomes and wakes any SMTP reply waiting on a hold."""
        if not isinstance(options, dict) or set(options) - {"smtp_mode", "dav_password", "dav_status"}:
            raise ValueError("unsupported fixture control")
        if options.get("smtp_mode", "accept") not in {"accept", "reject", "close", "hold"}:
            raise ValueError("unsupported SMTP fixture mode")
        if not isinstance(options.get("dav_password", ""), str):
            raise ValueError("invalid DAV fixture password type")
        if options.get("dav_status", 401) not in {401, 418}:
            raise ValueError("unsupported DAV fixture refusal")
        with self.changed:
            for field, value in options.items():
                setattr(self, field, value)
            self.changed.notify_all()


def decoded(value):
    """Returns an SMTP SASL field or empty bytes for invalid base64."""
    try:
        return base64.b64decode(value, validate=True)
    except (binascii.Error, ValueError):
        return b""


class Relay(socketserver.StreamRequestHandler):
    """Accepts one SMTP transaction using encrypted PLAIN or LOGIN authentication."""

    def handle(self):
        """Runs the SMTP session and quietly ends a disconnected connection."""
        self.state = self.server.state
        self.connection.settimeout(45)
        self.secure = False
        self.authenticated = False
        self.recipients = []
        with self.state.changed:
            self.state.smtp_connections += 1
        try:
            self.reply(b"220 smtp.example.com ESMTP fixture")
            self.dialogue()
        except (OSError, EOFError, UnicodeError):
            return

    def reply(self, line):
        """Writes one SMTP reply line without logging client commands."""
        self.wfile.write(line + b"\r\n")

    def read(self):
        """Reads a bounded line and stops if the client leaves."""
        line = self.rfile.readline(65_536)
        if not line:
            raise EOFError
        return line.rstrip(b"\r\n")

    def dialogue(self):
        """Dispatches the commands needed by the production mail transport."""
        while True:
            command, _, rest = self.read().partition(b" ")
            match command.upper():
                case b"EHLO" | b"HELO":
                    self.reply(b"250-smtp.example.com")
                    self.reply(b"250 AUTH PLAIN LOGIN" if self.secure else b"250 STARTTLS")
                case b"STARTTLS" if not self.secure:
                    self.starttls()
                case b"AUTH" if self.secure:
                    self.authenticate(rest)
                case b"MAIL" if self.authenticated:
                    self.recipients = []
                    self.reply(b"250 2.1.0 sender accepted")
                case b"RCPT" if self.authenticated:
                    self.recipients.append(rest.partition(b":")[2].strip(b" <>").decode("ascii"))
                    self.reply(b"250 2.1.5 recipient accepted")
                case b"DATA" if self.recipients:
                    if not self.data():
                        return
                case b"RSET":
                    self.recipients = []
                    self.reply(b"250 reset")
                case b"QUIT":
                    self.reply(b"221 goodbye")
                    return
                case _:
                    self.reply(b"530 TLS and authentication required")

    def starttls(self):
        """Upgrades the connected socket before the relay offers AUTH."""
        self.reply(b"220 2.0.0 start TLS")
        self.rfile.close()
        self.wfile.close()
        self.connection = self.server.tls.wrap_socket(self.connection, server_side=True)
        self.request = self.connection
        self.rfile = self.connection.makefile("rb")
        self.wfile = self.connection.makefile("wb", buffering=0)
        self.secure = True

    def authenticate(self, arguments):
        """Checks fixture credentials without retaining either SASL payload."""
        mechanism, _, initial = arguments.partition(b" ")
        if mechanism.upper() == b"PLAIN":
            if not initial:
                self.reply(b"334 ")
                initial = self.read()
            parts = decoded(initial).split(b"\x00")
            correct = parts[-2:] == [SMTP_LOGIN, SMTP_PASSWORD]
        elif mechanism.upper() == b"LOGIN":
            if not initial:
                self.reply(b"334 VXNlcm5hbWU6")
                initial = self.read()
            self.reply(b"334 UGFzc3dvcmQ6")
            correct = [decoded(initial), decoded(self.read())] == [SMTP_LOGIN, SMTP_PASSWORD]
        else:
            correct = False
        with self.state.changed:
            self.authenticated = correct and self.state.smtp_mode != "reject"
            if self.authenticated:
                self.state.smtp_auth += 1
        self.reply(b"235 2.7.0 authenticated" if self.authenticated else b"535 5.7.8 denied")

    def data(self):
        """Discards DATA bytes and optionally withholds the final acknowledgement."""
        self.reply(b"354 end data with a period")
        while self.read() != b".":
            pass
        with self.state.changed:
            self.state.smtp_messages.extend(self.recipients)
            self.state.changed.wait_for(lambda: self.state.smtp_mode != "hold", timeout=35)
            if self.state.smtp_mode in {"close", "hold"}:
                self.connection.shutdown(2)
                self.connection.close()
                return False
            self.state.smtp_accepted += 1
        self.reply(b"250 2.0.0 message accepted")
        self.recipients = []
        return True


class SocketServer(socketserver.ThreadingTCPServer):
    """Uses independent workers so a held message does not block the fixture control API."""

    daemon_threads = True
    allow_reuse_address = True


class HttpFixture(BaseHTTPRequestHandler):
    """Serves CalDAV collections over TLS and loopback-only test controls."""

    def parse_request(self):
        """Count every DAV HTTP method, including unimplemented ones, before replying."""
        parsed = super().parse_request()
        if parsed and not self.server.control:
            with self.server.state.changed:
                methods = self.server.state.dav_methods
                # The diagnostics expose method counters only. An unknown
                # method can be arbitrary client input, so do not store it.
                if self.command == "GET" and self.path.startswith("/feeds/"):
                    self.server.state.feed_requests += 1
                else:
                    method = self.command if self.command in {"PROPFIND", "REPORT", "PUT"} else "other"
                    methods[method] = methods.get(method, 0) + 1
        return parsed

    def log_message(self, _format, *_args):
        """Suppresses request logging, including auth-failure controls."""

    def send(self, body, status=200, content_type="application/json"):
        """Replies with a complete, explicitly framed HTTP response."""
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        """Serves test feeds over TLS and counters on the control listener."""
        if not self.server.control:
            for name, hour in (("personal", 9), ("team", 11)):
                if self.path == f"/feeds/{name}.ics?token={FEED_TOKEN}":
                    day = datetime.now(timezone.utc).strftime("%Y%m%d")
                    body = "\r\n".join((
                        "BEGIN:VCALENDAR", "VERSION:2.0", "BEGIN:VEVENT",
                        f"UID:rpc-feed-{name}@example.net", f"DTSTART:{day}T{hour:02}0000Z",
                        f"DTEND:{day}T{hour+1:02}0000Z", "SUMMARY:Busy", "END:VEVENT",
                        "END:VCALENDAR", "",
                    ))
                    return self.send(body.encode(), content_type="text/calendar")
        if not self.server.control or self.path != "/stats":
            return self.send(b"", 404)
        self.send(json.dumps(self.server.state.snapshot()).encode())

    def do_POST(self):
        """Edits fixture controls only from inside the fixture container."""
        if not self.server.control or self.path != "/control":
            return self.send(b"", 404)
        try:
            length = int(self.headers["Content-Length"])
            if not 0 < length <= 4096:
                raise ValueError("invalid fixture control size")
            self.server.state.apply(json.loads(self.rfile.read(length)))
        except (TypeError, ValueError):
            return self.send(b"", 400)
        self.send(b"{}")

    def do_PROPFIND(self):
        """Checks DAV auth and answers native discovery requests."""
        self.dav_reply(self.dav_responses)

    def do_REPORT(self):
        """Answer calendar queries with an empty set of events."""
        self.dav_reply(lambda: "")

    def do_PUT(self):
        """Accepts a test booking only into the authenticated writable DAV collection."""
        state = self.server.state
        with state.changed:
            password = state.dav_password
        auth = base64.b64encode(f"{DAV_LOGIN}:{password}".encode()).decode()
        if self.server.control or self.headers.get("Authorization") != f"Basic {auth}":
            return self.send(b"", 401)
        if not self.path.startswith(DAV_HOME + "work/") or not self.path.endswith(".ics"):
            return self.send(b"", 403)
        length = int(self.headers.get("Content-Length", 0))
        if not 0 < length <= 65_536 or b"BEGIN:VEVENT" not in self.rfile.read(length):
            return self.send(b"", 400)
        self.send(b"", 201)

    def dav_reply(self, build_responses):
        """Authenticate and consume a DAV request before sending a multistatus."""
        if self.server.control:
            return self.send(b"", 405)
        state = self.server.state
        with state.changed:
            password = state.dav_password
            failure = state.dav_status
        auth = base64.b64encode(f"{DAV_LOGIN}:{password}".encode()).decode()
        if self.headers.get("Authorization") != f"Basic {auth}":
            return self.send(PROVIDER_CANARY, failure, "text/plain")
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        xml = f'<multistatus xmlns="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">{build_responses()}</multistatus>'
        self.send(xml.encode(), 207, "application/xml")

    def dav_responses(self):
        """Returns principal, home set, or collection properties requested by discovery."""
        if self.headers.get("Depth") == "1":
            return "".join(
                self.dav_collection(name, extra)
                for name, extra in [("work", "<write/>"), ("busy", "<c:read-free-busy/>")]
            )
        return self.dav_entry(
            self.path,
            f"<current-user-principal><href>{DAV_PRINCIPAL}</href></current-user-principal>"
            f"<c:calendar-home-set><href>{DAV_HOME}</href></c:calendar-home-set>"
            '<c:calendar-user-address-set><href>mailto:owner@example.net</href></c:calendar-user-address-set>',
        )

    @classmethod
    def dav_collection(cls, name, extra):
        """Returns one calendar with read rights and the requested extra privilege."""
        return cls.dav_entry(
            DAV_HOME + name + "/",
            f"<displayname>{name.title()}</displayname>"
            "<resourcetype><collection/><c:calendar/></resourcetype>"
            "<current-user-privilege-set><privilege><read/></privilege>"
            f"<privilege>{extra}</privilege></current-user-privilege-set>",
        )

    @staticmethod
    def dav_entry(path, properties):
        """Wraps the collection properties in a DAV multistatus response entry."""
        return (
            f"<response><href>{escape(path)}</href><propstat><prop>{properties}</prop>"
            "<status>HTTP/1.1 200 OK</status></propstat></response>"
        )


def main():
    """Starts all fixtures with a disposable shared certificate and control listener."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("certificates", type=Path)
    args = parser.parse_args()
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(args.certificates / "server.crt", args.certificates / "server.key")
    state = State()

    with (
        SocketServer(("0.0.0.0", 587), Relay) as relay,
        ThreadingHTTPServer(("0.0.0.0", 443), HttpFixture) as dav,
        ThreadingHTTPServer(("127.0.0.1", 8080), HttpFixture) as control,
    ):
        relay.state, relay.tls = state, tls
        dav.state, dav.control = state, False
        dav.socket = tls.wrap_socket(dav.socket, server_side=True)
        control.state, control.control = state, True
        Thread(target=relay.serve_forever, daemon=True).start()
        Thread(target=dav.serve_forever, daemon=True).start()
        control.serve_forever()


if __name__ == "__main__":
    main()
