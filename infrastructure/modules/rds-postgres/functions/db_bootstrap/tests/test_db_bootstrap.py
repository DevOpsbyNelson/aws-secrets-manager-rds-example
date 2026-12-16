"""Unit tests for db_bootstrap. No database or AWS access needed.

Run from infrastructure/modules/rds-postgres/functions/db_bootstrap:
    python3 -m unittest discover -s tests -v
"""

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import db_bootstrap as b  # noqa: E402


class ScramTest(unittest.TestCase):
    def test_rfc7677_vector(self):
        # RFC 7677, section 3 (user "user", password "pencil").
        scram = b._Scram("pencil")
        scram.nonce = "rOprNGfwEbeRWgbNEkqO"
        scram.first_bare = "n=user,r=rOprNGfwEbeRWgbNEkqO"
        server_first = "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096"
        self.assertEqual(
            scram.client_final(server_first),
            "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=",
        )
        scram.verify_server("v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=")

    def test_rejects_forged_server_signature(self):
        scram = b._Scram("pencil")
        scram.nonce = "rOprNGfwEbeRWgbNEkqO"
        scram.first_bare = "n=user,r=rOprNGfwEbeRWgbNEkqO"
        scram.client_final("r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096")
        with self.assertRaises(b.PostgresError):
            scram.verify_server("v=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")

    def test_rejects_server_nonce_not_extending_ours(self):
        scram = b._Scram("pencil")
        with self.assertRaises(b.PostgresError):
            scram.client_final("r=somebodyelse,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096")

    def test_client_first_has_no_channel_binding(self):
        self.assertTrue(b._Scram("x").client_first().startswith("n,,n=,r="))


class QuotingTest(unittest.TestCase):
    def test_identifiers(self):
        self.assertEqual(b.quote_identifier("app_user"), '"app_user"')
        for bad in ['x"; DROP ROLE postgres; --', "App", "", "a" * 64, "1abc"]:
            with self.assertRaises(ValueError, msg=bad):
                b.quote_identifier(bad)

    def test_literals(self):
        self.assertEqual(b.quote_literal("it's"), "'it''s'")
        self.assertEqual(b.quote_literal("back\\slash"), "'back\\slash'")
        with self.assertRaises(ValueError):
            b.quote_literal("nul\x00")


class FakeConnection:
    """Records queries; answers the role lookup with `existing_roles`."""

    instances = []

    def __init__(self, host, port, user, password, database, existing_roles=()):
        self.args = (host, port, user, password, database)
        self.queries = []
        self.closed = False
        self.existing_roles = existing_roles
        FakeConnection.instances.append(self)

    def query(self, sql):
        self.queries.append(sql)
        if sql.startswith("SELECT 1 FROM pg_roles"):
            return [["1"]] if any(f"'{r}'" in sql for r in self.existing_roles) else []
        return []

    def close(self):
        self.closed = True


MASTER = {"username": "postgres_admin", "password": "master-pw"}
APP = {"host": "db.example", "port": 5432, "dbname": "appdb", "username": "app_user", "password": "app'pw"}


class EnsureAppUserTest(unittest.TestCase):
    def setUp(self):
        FakeConnection.instances = []

    def test_creates_missing_user_as_master(self):
        result = b.ensure_app_user(MASTER, APP, connect=FakeConnection)
        conn = FakeConnection.instances[0]
        self.assertEqual(result, {"status": "created", "username": "app_user"})
        self.assertEqual(conn.args, ("db.example", 5432, "postgres_admin", "master-pw", "appdb"))
        sql = conn.queries[1]
        self.assertIn("CREATE ROLE \"app_user\" WITH LOGIN PASSWORD 'app''pw';", sql)
        self.assertIn('GRANT CONNECT ON DATABASE "appdb" TO "app_user";', sql)
        self.assertTrue(sql.strip().startswith("BEGIN;") and sql.strip().endswith("COMMIT;"))
        self.assertTrue(conn.closed)

    def test_resets_password_of_existing_user(self):
        def connect(*args):
            return FakeConnection(*args, existing_roles=("app_user",))

        result = b.ensure_app_user(MASTER, APP, connect=connect)
        self.assertEqual(result["status"], "updated")
        self.assertIn('ALTER ROLE "app_user" WITH LOGIN PASSWORD', FakeConnection.instances[0].queries[1])

    def test_skips_once_rotation_took_over(self):
        result = b.ensure_app_user(MASTER, dict(APP, username="app_user_clone"), connect=FakeConnection)
        self.assertEqual(result["status"], "skipped")
        self.assertEqual(FakeConnection.instances, [])

    def test_result_never_contains_passwords(self):
        result = b.ensure_app_user(MASTER, APP, connect=FakeConnection)
        self.assertNotIn("app'pw", repr(result))
        self.assertNotIn("master-pw", repr(result))


class PackagingTest(unittest.TestCase):
    def test_ca_bundle_is_shipped(self):
        with open(b.CA_BUNDLE) as f:
            self.assertGreater(f.read().count("BEGIN CERTIFICATE"), 10)


if __name__ == "__main__":
    unittest.main()
