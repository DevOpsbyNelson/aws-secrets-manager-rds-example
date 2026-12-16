"""Creates the application's PostgreSQL user from its Secrets Manager secret.

Invoked by OpenTofu (aws_lambda_invocation) inside the database's VPC, once per instance, before
the user's password rotation is turned on. This is the only place the user and its privileges are
defined: it creates the user (or resets its password to the secret's value) and grants its
privileges. The rotation function later grants this user to <user>_clone, so both alternating
users share them.

Event: {"master_secret_arn": "...", "app_secret_arn": "..."}

Only the Python standard library and boto3 (part of the Lambda runtime) are used, so the
function needs no build step: a minimal PostgreSQL client below speaks the wire protocol over
TLS (certificate checked against the RDS CA bundle) with SCRAM-SHA-256 or MD5 authentication.
"""

import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import socket
import ssl
import struct

CA_BUNDLE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "rds-ca-bundle.pem")
IDENTIFIER = re.compile(r"^[a-z_][a-z0-9_]{0,62}$")


class PostgresError(Exception):
    """An error reported by the server or a protocol violation."""


class Connection:
    """Just enough of the PostgreSQL frontend/backend protocol (v3) to run simple queries."""

    def __init__(self, host, port, user, password, database, ca_file=CA_BUNDLE, require_tls=True, timeout=15):
        raw = socket.create_connection((host, int(port)), timeout=timeout)
        try:
            self.sock = self._start_tls(raw, host, ca_file, require_tls)
            self._buffer = b""
            self._startup(user, password, database)
        except BaseException:
            raw.close()
            raise

    # --- transport ---------------------------------------------------------------

    @staticmethod
    def _start_tls(raw, host, ca_file, require_tls):
        raw.sendall(struct.pack("!ii", 8, 80877103))  # SSLRequest
        answer = raw.recv(1)
        if answer == b"S":
            context = ssl.create_default_context(cafile=ca_file)  # verifies the chain and the host name
            return context.wrap_socket(raw, server_hostname=host)
        if require_tls:
            raise PostgresError("server refused TLS")
        return raw

    def _send(self, kind, payload=b""):
        self.sock.sendall(kind + struct.pack("!i", len(payload) + 4) + payload)

    def _read_exact(self, size):
        while len(self._buffer) < size:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise PostgresError("connection closed by the server")
            self._buffer += chunk
        data, self._buffer = self._buffer[:size], self._buffer[size:]
        return data

    def _receive(self):
        kind = self._read_exact(1)
        (length,) = struct.unpack("!i", self._read_exact(4))
        return kind, self._read_exact(length - 4)

    @staticmethod
    def _error_text(payload):
        fields = {}
        for part in payload.split(b"\x00"):
            if part:
                fields[chr(part[0])] = part[1:].decode("utf-8", "replace")
        return f"{fields.get('S', 'ERROR')} {fields.get('C', '')}: {fields.get('M', 'unknown error')}"

    # --- startup and authentication ------------------------------------------------

    def _startup(self, user, password, database):
        params = b"".join(k.encode() + b"\x00" + v.encode() + b"\x00" for k, v in (("user", user), ("database", database)))
        body = struct.pack("!i", 196608) + params + b"\x00"  # protocol 3.0
        self.sock.sendall(struct.pack("!i", len(body) + 4) + body)

        scram = None
        while True:
            kind, payload = self._receive()
            if kind == b"E":
                raise PostgresError(self._error_text(payload))
            if kind == b"Z":
                return
            if kind != b"R":
                continue  # ParameterStatus, BackendKeyData, notices
            (code,) = struct.unpack("!i", payload[:4])
            data = payload[4:]
            if code == 0:  # AuthenticationOk
                continue
            if code == 3:  # cleartext, only ever inside TLS here
                self._send(b"p", password.encode() + b"\x00")
            elif code == 5:  # MD5
                inner = hashlib.md5(password.encode() + user.encode()).hexdigest()
                outer = hashlib.md5(inner.encode() + data[:4]).hexdigest()
                self._send(b"p", b"md5" + outer.encode() + b"\x00")
            elif code == 10:  # SASL: pick SCRAM-SHA-256
                mechanisms = [m.decode() for m in data.split(b"\x00") if m]
                if "SCRAM-SHA-256" not in mechanisms:
                    raise PostgresError(f"no supported SASL mechanism in {mechanisms}")
                scram = _Scram(password)
                first = scram.client_first().encode()
                self._send(b"p", b"SCRAM-SHA-256\x00" + struct.pack("!i", len(first)) + first)
            elif code == 11:  # SASLContinue
                self._send(b"p", scram.client_final(data.decode()).encode())
            elif code == 12:  # SASLFinal
                scram.verify_server(data.decode())
            else:
                raise PostgresError(f"unsupported authentication method {code}")

    # --- queries -------------------------------------------------------------------

    def query(self, sql):
        """Runs one or more statements (simple query protocol); returns the rows as lists of text."""
        self._send(b"Q", sql.encode() + b"\x00")
        rows, error = [], None
        while True:
            kind, payload = self._receive()
            if kind == b"D":
                (count,) = struct.unpack("!h", payload[:2])
                offset, row = 2, []
                for _ in range(count):
                    (size,) = struct.unpack("!i", payload[offset : offset + 4])
                    offset += 4
                    if size < 0:
                        row.append(None)
                    else:
                        row.append(payload[offset : offset + size].decode())
                        offset += size
                rows.append(row)
            elif kind == b"E":
                error = self._error_text(payload)
            elif kind == b"Z":
                if error:
                    raise PostgresError(error)
                return rows

    def close(self):
        try:
            self._send(b"X")
        finally:
            self.sock.close()


class _Scram:
    """SCRAM-SHA-256 client (RFC 5802/7677) without channel binding."""

    def __init__(self, password):
        self.password = password.encode()
        self.nonce = base64.b64encode(secrets.token_bytes(18)).decode()
        self.first_bare = f"n=,r={self.nonce}"  # PostgreSQL takes the user name from the startup message

    def client_first(self):
        return "n,," + self.first_bare

    def client_final(self, server_first):
        attrs = dict(item.split("=", 1) for item in server_first.split(","))
        if not attrs["r"].startswith(self.nonce):
            raise PostgresError("SCRAM nonce mismatch")
        salted = hashlib.pbkdf2_hmac("sha256", self.password, base64.b64decode(attrs["s"]), int(attrs["i"]))
        client_key = hmac.digest(salted, b"Client Key", "sha256")
        without_proof = f"c=biws,r={attrs['r']}"
        self.auth_message = f"{self.first_bare},{server_first},{without_proof}".encode()
        signature = hmac.digest(hashlib.sha256(client_key).digest(), self.auth_message, "sha256")
        proof = bytes(a ^ b for a, b in zip(client_key, signature))
        self.server_key = hmac.digest(salted, b"Server Key", "sha256")
        return f"{without_proof},p={base64.b64encode(proof).decode()}"

    def verify_server(self, server_final):
        attrs = dict(item.split("=", 1) for item in server_final.split(","))
        expected = hmac.digest(self.server_key, self.auth_message, "sha256")
        if "v" not in attrs or not hmac.compare_digest(base64.b64decode(attrs["v"]), expected):
            raise PostgresError("SCRAM server signature mismatch")


# --- SQL -------------------------------------------------------------------------------


def quote_identifier(name):
    if not IDENTIFIER.match(name):
        raise ValueError(f"unexpected identifier {name!r}")
    return f'"{name}"'


def quote_literal(value):
    # standard_conforming_strings is on (the default since PostgreSQL 9.1): only quotes need escaping.
    if "\x00" in value:
        raise ValueError("NUL byte in literal")
    return "'" + value.replace("'", "''") + "'"


def bootstrap_sql(app_user, app_password, db_name, exists):
    user = quote_identifier(app_user)
    verb = "ALTER" if exists else "CREATE"
    # The app user's privileges (the clone inherits them). Adjust to what the application needs.
    return f"""
BEGIN;
{verb} ROLE {user} WITH LOGIN PASSWORD {quote_literal(app_password)};
GRANT CONNECT ON DATABASE {quote_identifier(db_name)} TO {user};
GRANT USAGE, CREATE ON SCHEMA public TO {user};
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO {user};
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO {user};
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO {user};
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO {user};
COMMIT;
"""


def ensure_app_user(master, app, connect=Connection):
    """Creates the app user, or resets its password to the secret's; returns what was done."""
    if app["username"].endswith("_clone"):
        # Rotation has already taken over: the secret points at the alternate user.
        return {"status": "skipped", "reason": "rotation already manages the user", "username": app["username"]}

    conn = connect(app["host"], app.get("port", 5432), master["username"], master["password"], app["dbname"])
    try:
        literal = quote_literal(app["username"])
        exists = bool(conn.query(f"SELECT 1 FROM pg_roles WHERE rolname = {literal}"))
        conn.query(bootstrap_sql(app["username"], app["password"], app["dbname"], exists))
    finally:
        conn.close()
    return {"status": "updated" if exists else "created", "username": app["username"]}


def handler(event, _context):
    import boto3  # in the Lambda runtime; imported here so the module loads without it in tests

    client = boto3.client("secretsmanager")

    def secret(arn):
        return json.loads(client.get_secret_value(SecretId=arn)["SecretString"])

    result = ensure_app_user(secret(event["master_secret_arn"]), secret(event["app_secret_arn"]))
    print(json.dumps(result))  # no passwords: only status and user name
    return result
