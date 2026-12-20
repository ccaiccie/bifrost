# Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.4
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Unit tests for reading a whole number from the environment (db.env_int): a valid value is
used, and an unset or empty variable or a value that is not a whole number gives the default, the last
with a warning that names the variable. A warning logged before the database log handler is attached is
handed to that handler when it is, without being logged again, and a wrong value read while db.py is
being imported gives the default and its warning in a fresh process. Needs no database.

  cd webapp && python -m unittest discover -s tests -v
"""
import logging
import os
import subprocess
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import db  # noqa: E402

NAME = "BIFROST_TEST_WHOLE_NUMBER"


class EnvInt(unittest.TestCase):
    def test_a_valid_value(self):
        with mock.patch.dict(os.environ, {NAME: "42"}):
            self.assertEqual(db.env_int(NAME, 7), 42)

    def test_an_unset_variable(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop(NAME, None)
            self.assertEqual(db.env_int(NAME, 7), 7)

    def test_an_empty_value(self):
        with mock.patch.dict(os.environ, {NAME: ""}):
            self.assertEqual(db.env_int(NAME, 7), 7)

    def test_a_value_that_is_not_a_whole_number(self):
        with mock.patch.dict(os.environ, {NAME: "5m"}), mock.patch.object(db, "_env_held", []), \
                self.assertLogs("bifrost.db", level="WARNING") as logged:
            self.assertEqual(db.env_int(NAME, 7), 7)
        self.assertEqual(logged.output, [
            f"WARNING:bifrost.db:{NAME}='5m' is not a whole number; using the default 7"])

    def test_a_warning_before_the_database_handler_reaches_it_once(self):
        name = NAME + "_HELD"
        stored = []
        with mock.patch.dict(os.environ, {name: "x"}), mock.patch.object(db, "_env_held", []), \
                mock.patch.object(db, "_env_db_handler", None), \
                mock.patch.object(db.DbLogHandler, "emit", lambda handler, record: stored.append(record)):
            with self.assertLogs("bifrost.db", level="WARNING"):
                db.env_int(name, 7)
            try:
                with self.assertNoLogs("bifrost.db", level="WARNING"):
                    db.attach_db_logging()
                db.attach_db_logging()
            finally:
                root = logging.getLogger()
                for handler in [h for h in root.handlers if isinstance(h, db.DbLogHandler)]:
                    root.removeHandler(handler)
        self.assertEqual([r.getMessage() for r in stored],
                         [f"{name}='x' is not a whole number; using the default 7"])


class ReadWhileImporting(unittest.TestCase):
    def test_wrong_values_while_db_is_imported(self):
        env = dict(os.environ, DB_CONNECT_TIMEOUT="fem", DB_STATEMENT_TIMEOUT_MS="x")
        done = subprocess.run(
            [sys.executable, "-c", "import db; print(db._CONNECT_TIMEOUT, db._STATEMENT_TIMEOUT_MS)"],
            cwd=os.path.join(os.path.dirname(__file__), ".."), env=env,
            capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.strip(), "5 30000")
        self.assertEqual(done.stderr.count(
            "DB_CONNECT_TIMEOUT='fem' is not a whole number; using the default 5"), 1, done.stderr)
        self.assertEqual(done.stderr.count(
            "DB_STATEMENT_TIMEOUT_MS='x' is not a whole number; using the default 30000"), 1, done.stderr)


if __name__ == "__main__":
    unittest.main()
