# Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.4
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Integration test: the schema setup in db.bring_up() is skipped when db.setup_state() equals the
state stored when the setup last completed, and runs when something has changed (needs the database).

  # inside the webapp container (WORKDIR /app), once the database is up:
  python tests/citest_setup_state.py

Exits with 1 when a check fails. Drops the chunks it creates and leaves the stored state matching the
database and the code."""
import os
import sys
import threading
import time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import db  # noqa: E402
import settings  # noqa: E402

RESULTS = []

# Samples far after any real data, so that they land in a chunk of their own without making the
# raw data older than the aggregates (which would be work for the setup).
SAMPLE_IFACE = -538
SAMPLE_FROM = "now() + INTERVAL '400 days'"
SAMPLE_TO = "now() + INTERVAL '400 days 3 hours'"
CHUNKS_AFTER = "now() + INTERVAL '300 days'"
WRITER_SID = "citest-setup-state-writer"
PENDING_USER = "citest-setup-state-user"


def check(name, passed, detail=""):
    RESULTS.append((name, bool(passed), detail))


def stored():
    with db.cursor(dict_rows=False) as c:
        c.execute("SELECT value FROM app_setting WHERE key = 'setup_state'")
        row = c.fetchone()
    return row[0] if row else None


def bring_up_counted():
    """Run db.bring_up() and count the calls to ensure_pg_config. Returns (result, calls)."""
    calls = []
    original = db.ensure_pg_config

    def counted():
        calls.append(1)
        return original()

    db.ensure_pg_config = counted
    try:
        ok = db.bring_up()
    finally:
        db.ensure_pg_config = original
    return ok, len(calls)


def sample_chunks(cur):
    cur.execute("SELECT count(*) FROM timescaledb_information.chunks "
                "WHERE hypertable_schema = 'public' AND hypertable_name = 'if_sample'")
    return cur.fetchone()[0]


def check_skipped_after_completed():
    ok1, _ = bring_up_counted()          # completes the setup if this stack has not stored a state
    ok2, calls = bring_up_counted()
    check("after a completed setup, bring_up does not call ensure_pg_config",
          ok1 and ok2 and calls == 0, f"bring_up={ok1}/{ok2}, ensure_pg_config calls={calls}")


def check_stable_under_operation():
    before = db.setup_state()
    conn = db.autocommit_conn()
    try:
        with conn.cursor() as cur:
            n0 = sample_chunks(cur)
            cur.execute("INSERT INTO if_sample (time, interface_id, in_octets, out_octets) "
                        f"SELECT t, %s, 1000, 2000 FROM generate_series({SAMPLE_FROM}, {SAMPLE_TO}, "
                        "INTERVAL '5 minutes') AS t", (SAMPLE_IFACE,))
            n1 = sample_chunks(cur)
            # A refresh as the policy does it: a recent window of the real data.
            cur.execute("CALL refresh_continuous_aggregate('if_sample_1h', now() - INTERVAL '5 hours', "
                        "now() - INTERVAL '1 hour')")
            after = db.setup_state()
            check("the state is the same after a new chunk and a refreshed aggregate",
                  before is not None and before == after and n1 > n0,
                  f"chunks {n0}->{n1}, state {before} -> {after}")
    finally:
        with conn.cursor() as cur:
            cur.execute(f"SELECT drop_chunks('if_sample', newer_than => {CHUNKS_AFTER})")
        conn.close()


def check_dropped_index():
    before = db.setup_state()
    conn = db.autocommit_conn()
    try:
        with conn.cursor() as cur:
            cur.execute("DROP INDEX IF EXISTS app_session_expiry")
            changed = db.setup_state()
            ok, calls = bring_up_counted()
            cur.execute("SELECT to_regclass('public.app_session_expiry') IS NOT NULL")
            back = cur.fetchone()[0]
    finally:
        conn.close()
    now = db.setup_state()
    check("a dropped index changes the state, the setup runs, the index is back and the state stored",
          changed is not None and changed != before and ok and calls == 1 and back
          and now == before and stored() == now,
          f"changed={changed != before}, bring_up={ok}, calls={calls}, index back={back}, "
          f"stored matches={stored() == now}")


def check_code_change():
    original = db._code_digest
    db._code_digest = lambda: "0" * 64
    try:
        ok, calls = bring_up_counted()
    finally:
        db._code_digest = original
    check("a different code fingerprint makes bring_up run the setup", ok and calls == 1,
          f"bring_up={ok}, ensure_pg_config calls={calls}")
    bring_up_counted()                   # stores the state of the real code again


def check_no_stored_state():
    with db.cursor(dict_rows=False) as c:
        c.execute("DELETE FROM app_setting WHERE key = 'setup_state'")
    ok, calls = bring_up_counted()
    check("with no stored state, bring_up runs the setup and stores the state",
          ok and calls == 1 and stored() == db.setup_state(),
          f"bring_up={ok}, ensure_pg_config calls={calls}, stored={stored()}")


def check_pending_work():
    """A user without a group is work for the setup: the state is unknown and the setup runs."""
    try:
        with db.cursor(dict_rows=False) as c:
            c.execute("INSERT INTO app_user (username, pw_hash) VALUES (%s, 'x')", (PENDING_USER,))
        pending = db.setup_state()
        ok, calls = bring_up_counted()
        with db.cursor(dict_rows=False) as c:
            c.execute("SELECT group_id IS NOT NULL FROM app_user WHERE username = %s", (PENDING_USER,))
            grouped = c.fetchone()[0]
        now = db.setup_state()
        check("pending work makes the state unknown, the setup runs and the state is stored again",
              pending is None and ok and calls == 1 and grouped and now is not None and stored() == now,
              f"state with pending work={pending}, bring_up={ok}, calls={calls}, user grouped={grouped}, "
              f"stored matches={now is not None and stored() == now}")
    finally:
        with db.cursor(dict_rows=False) as c:
            c.execute("DELETE FROM app_user WHERE username = %s", (PENDING_USER,))
            c.execute("DELETE FROM app_group WHERE name = %s", (f"bruker:{PENDING_USER}",))


def check_other_time_zone():
    """A time-zone setting the daily aggregate is not built for is work for the setup. Only the
    setting changes; the aggregate is not rebuilt."""
    with db.cursor(dict_rows=False) as c:
        c.execute("SELECT value FROM app_setting WHERE key = 'timezone'")
        row = c.fetchone()
    other = "UTC" if db._configured_tz() != "UTC" else "Europe/Oslo"
    try:
        with db.cursor(dict_rows=False) as c:
            c.execute("INSERT INTO app_setting (key, value) VALUES ('timezone', %s) "
                      "ON CONFLICT (key) DO UPDATE SET value = excluded.value", (other,))
        settings._cache.pop("timezone", None)
        state = db.setup_state()
        conn = db._setup_state_conn()
        try:
            with conn.cursor() as cur:
                _state, pending, _tz = db._read_setup_state(cur)
        finally:
            conn.close()
    finally:
        with db.cursor(dict_rows=False) as c:
            if row is None:
                c.execute("DELETE FROM app_setting WHERE key = 'timezone'")
            else:
                c.execute("UPDATE app_setting SET value = %s WHERE key = 'timezone'", (row[0],))
        settings._cache.pop("timezone", None)
    restored = db.setup_state()
    check("a daily aggregate built for another time zone makes the state unknown",
          state is None and pending == "the daily aggregate is built for another time zone"
          and restored is not None and restored == stored(),
          f"zone={other}, state={state}, pending={pending}, restored matches={restored == stored()}")


def check_write_waits_for_setup():
    """A write that is open while the setup runs waits for the setup or makes it wait; neither
    side fails with a deadlock."""
    result = {}

    def setup():
        original = db.ensure_pg_config

        def timed():
            try:
                return original()
            except Exception as e:  # noqa: BLE001 - reported by the check below
                result["setup_error"] = f"{type(e).__name__}: {e}"
                raise
            finally:
                result["setup_done"] = time.monotonic()

        db.ensure_pg_config = timed
        try:
            result["bring_up"] = db.bring_up()
        finally:
            db.ensure_pg_config = original

    writer = db.autocommit_conn()
    writer.autocommit = False
    committed = None
    writer_error = None
    try:
        with writer.cursor() as cur:
            cur.execute("INSERT INTO app_session (sid, user_id, kind, expires_at) "
                        "VALUES (%s, NULL, 'admin', now() + INTERVAL '1 hour')", (WRITER_SID,))
            with db.cursor(dict_rows=False) as c:
                c.execute("DELETE FROM app_setting WHERE key = 'setup_state'")
            t = threading.Thread(target=setup)
            t.start()
            time.sleep(2)
            try:
                cur.execute("SELECT count(*) FROM app_user")
                cur.fetchone()
                writer.commit()
                committed = time.monotonic()
            except Exception as e:  # noqa: BLE001 - reported by the check below
                writer_error = f"{type(e).__name__}: {e}"
                writer.rollback()
            t.join(120)
    finally:
        writer.close()
        with db.cursor(dict_rows=False) as c:
            c.execute("DELETE FROM app_session WHERE sid = %s", (WRITER_SID,))
    done = result.get("setup_done")
    check("an open write and the setup wait for each other, without a deadlock",
          writer_error is None and "setup_error" not in result and result.get("bring_up")
          and committed is not None and done is not None and done > committed
          and stored() == db.setup_state(),
          f"writer error={writer_error}, setup error={result.get('setup_error')}, "
          f"bring_up={result.get('bring_up')}, setup completed after commit="
          f"{done is not None and committed is not None and done > committed}")


def run():
    db.await_boot_gate()
    check_skipped_after_completed()
    check_stable_under_operation()
    check_dropped_index()
    check_code_change()
    check_no_stored_state()
    check_pending_work()
    check_other_time_zone()
    check_write_waits_for_setup()

    print("\n=== setup state ===")
    failed = 0
    for name, passed, detail in RESULTS:
        if not passed:
            failed += 1
        d = f"  ({detail})" if detail else ""
        print(f"  [{'PASS' if passed else 'FAIL'}] {name}{d}")
    print(f"\n{len(RESULTS) - failed}/{len(RESULTS)} PASS")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(run())
