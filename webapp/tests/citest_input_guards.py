# Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.4
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Integration test for the guards that must stop bad input (needs the database).

We test that what should work works, and that what is wrong is stopped:
  - a POST without a CSRF token, or with a wrong one, is refused (403) and changes nothing,
  - re-scanning a host is a POST with the token: a GET is refused (405), and inside the cooldown the
    device is not queried,
  - discover asks a device once inside the cooldown, whatever the spelling of its address, an
    address registered in another spelling is refused as already registered, and an SNMPv3 user name
    with a control character is refused without querying the device,
  - the login `next` target only allows paths inside the app (no open redirect),
  - hostile text in a host or map name is shown escaped, never as markup,
  - a graph period given as dates (d_from/d_to) is answered with data when it can be used, and
    with a 400 that says why when it cannot.
  - a password that breaks the rule is refused when a user is added, when an admin sets a user's
    password, when a user changes their own, for the shared admin password and at the forced
    change; a longer one is required of an admin.

  # inside the webapp container (WORKDIR /app), once the database is up:
  python tests/citest_input_guards.py
"""
import os
import sys
import time
from datetime import date, timedelta
from urllib.parse import quote

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import db             # noqa: E402
import app as appmod  # noqa: E402

RESULTS = []
HOSTILE = '<img src=x onerror=alert(1)>'


def check(name, passed, detail=""):
    RESULTS.append((name, bool(passed), detail))


def admin_client():
    import sessions as srv
    cl = appmod.app.test_client()
    sid = srv.create("admin", None, 3600, ua="citest", ip="127.0.0.1")
    with cl.session_transaction() as s:
        s["admin"] = True
        s["csrf"] = "t"
        s["sid"] = sid
    return cl


def setting(key):
    with db.cursor() as c:
        c.execute("SELECT value FROM app_setting WHERE key=%s", (key,))
        r = c.fetchone()
        return r["value"] if r else None


def safe_next(target):
    with appmod.app.test_request_context("/login?next=" + quote(target, safe="")):
        return appmod._safe_next()


def on_login_page(fn, peer="127.0.0.1", **environ):
    """fn() evaluated while the login page is shown to a request that has passed the app's WSGI
    middleware (the peer stash and ProxyFix), from the direct peer `peer` with the given WSGI environ
    entries (headers as HTTP_*, set in the environ so that any text can be given)."""
    seen = []
    real = appmod.render_template
    appmod.render_template = lambda *a, **kw: seen.append(fn()) or ""
    try:
        appmod.app.test_client().get("/login?next=/maps", environ_overrides=dict(environ, REMOTE_ADDR=peer))
    finally:
        appmod.render_template = real
    return seen[0] if seen else "(the login page was not reached)"


def run():
    db.await_boot_gate()
    cl = admin_client()

    # --- CSRF: no token or a wrong token → 403, nothing changes; the right token works ---
    before = setting("our_name")
    form = {"key": "our_name", "value": "CSRF-should-not-save"}
    r = cl.post("/admin/settings/save", data=form)
    check("CSRF: POST without a token → 403", r.status_code == 403, r.status_code)
    r = cl.post("/admin/settings/save", data=form, headers={"X-CSRFToken": "wrong"})
    check("CSRF: POST with a wrong token → 403", r.status_code == 403, r.status_code)
    r = cl.post("/admin/settings/save", data=dict(form, csrf_token="wrong"))
    check("CSRF: POST with a wrong form token → 403", r.status_code == 403, r.status_code)
    check("CSRF: the refused requests changed nothing", setting("our_name") == before)
    r = appmod.app.test_client().post("/admin/login", data={"password": "x"})
    check("CSRF: an anonymous POST without a token → 403", r.status_code == 403, r.status_code)
    r = cl.post("/admin/settings/save", data=dict(form, value="CITEST name"), headers={"X-CSRFToken": "t"})
    check("CSRF: the right token is accepted", r.status_code == 200 and setting("our_name") == "CITEST name",
          r.status_code)
    cl.post("/admin/settings/save", data=dict(form, value=before or ""), headers={"X-CSRFToken": "t"})

    # --- re-scan queries the device: only a POST with the token, and not inside the cooldown ---
    with db.config() as cx:
        cx.execute("DELETE FROM host WHERE name='citest-rescan'")
        rid = cx.execute("INSERT INTO host (name, address, snmp_community) "
                         "VALUES ('citest-rescan','192.0.2.98','public') RETURNING id").fetchone()["id"]
        cx.commit()

    def asked():                                         # when the device was last queried
        with db.config() as cx:
            return cx.execute("SELECT last_snmp_at FROM host WHERE id=%s", (rid,)).fetchone()["last_snmp_at"]

    try:
        r = cl.get(f"/admin/host/{rid}/rescan")
        check("re-scan: GET → 405", r.status_code == 405, r.status_code)
        r = cl.post(f"/admin/host/{rid}/rescan")
        check("re-scan: POST without a token → 403", r.status_code == 403, r.status_code)
        check("re-scan: the refused requests did not query the device", asked() is None, asked())
        with db.config() as cx:
            cx.execute("UPDATE host SET last_snmp_at = now() WHERE id=%s", (rid,))
            cx.commit()
        stamp = asked()
        r = cl.post(f"/admin/host/{rid}/rescan", headers={"X-CSRFToken": "t"})
        check("re-scan: POST with the token → 200, and inside the cooldown the device is not queried",
              r.status_code == 200 and asked() == stamp, r.status_code)
    finally:
        with db.config() as cx:
            cx.execute("DELETE FROM host WHERE id=%s", (rid,))
            cx.commit()

    # --- discover: one attempt per address inside the cooldown, in any spelling of the address ---
    import i18n
    import settings as appsettings
    snmp_mod = appmod.snmp
    real_discover = snmp_mod.discover
    calls = []

    def stub_discover(address, **kw):                    # no SNMP traffic: counts the calls
        calls.append(address)
        return {"sysname": "citest-discover-stub", "interfaces": [
            {"if_index": 1, "if_name": "ge-0/0/1", "alias": "citest", "speed_mbps": 1000,
             "physical": True, "up": True, "sugg_role": None, "sugg_cp": None, "sugg_asn": None}]}

    buckets = ("discover:2001:db8::97", "discover:2001:db8::96")

    def forget_discover():
        with db.config() as cx:
            cx.execute("DELETE FROM rate_event WHERE bucket = ANY(%s)", (list(buckets),))
            cx.execute("DELETE FROM host WHERE name='citest-discover-v6'")
            cx.commit()

    def discover(address):
        return cl.post("/admin/discover", data={"address": address, "snmp_version": "2c",
                                                "snmp_community": "public"},
                       headers={"X-CSRFToken": "t"}).get_data(as_text=True)

    forget_discover()
    cooldown_text = i18n.t("msg.app.snmp_cooldown", cooldown=appsettings.snmp_cooldown_s()).split("{left}")[0]
    snmp_mod.discover = stub_discover
    try:
        discover("2001:db8::97")
        check("discover: a first attempt on an unregistered address queries the device once",
              len(calls) == 1, calls)
        body = discover("2001:db8::97")
        check("discover: a second attempt inside the cooldown is refused and does not query the device",
              cooldown_text in body and len(calls) == 1, calls)
        body = discover("2001:DB8:0:0::0097")
        check("discover: the same IPv6 address in another spelling is refused the same way",
              cooldown_text in body and len(calls) == 1, calls)
        with db.config() as cx:
            cx.execute("INSERT INTO host (name, address, snmp_community) "
                       "VALUES ('citest-discover-v6','2001:DB8:0::96','public')")
            cx.commit()
        body = discover("2001:db8::96")
        check("discover: a host stored in another spelling of the address is refused as registered",
              i18n.t("msg.app.address_registered", address="2001:db8::96", name="citest-discover-v6") in body
              and len(calls) == 1, calls)
        body = cl.post("/admin/discover", data={"address": "2001:db8::95", "snmp_version": "3",
                                                "snmp_user": "mon\x01itor", "snmp_auth_pass": "authpass123"},
                       headers={"X-CSRFToken": "t"}).get_data(as_text=True)
        check("discover: an SNMPv3 user name with a control character is refused and does not query the device",
              i18n.t("msg.snmp.secret_control_chars") in body and len(calls) == 1, calls)
    finally:
        snmp_mod.discover = real_discover
        forget_discover()

    # --- login `next`: only paths inside the app ---
    for target in ("//evil.example", "/\\evil.example", "https://evil.example/", "http:/evil.example",
                   "%2F%2Fevil.example", "/%2F/evil.example", "evil.example", "javascript:alert(1)"):
        check(f"next: {target!r} is refused", safe_next(target) is None, safe_next(target))
    for target in ("/maps", "/admin?tab=hosts"):
        check(f"next: {target!r} is allowed", safe_next(target) == target, safe_next(target))

    # --- client address: only a valid IP address, from X-Forwarded-For only behind a trusted peer ---
    for xff, want in (("203.0.113.7", "203.0.113.7"), ("203.0.113.7:4711", "203.0.113.7"),
                      ("2001:DB8::7", "2001:db8::7"), ("[2001:db8::7]:4711", "2001:db8::7")):
        got = on_login_page(appmod._client_ip, HTTP_X_FORWARDED_FOR=xff)
        check(f"client address: X-Forwarded-For {xff!r} via a trusted peer gives {want}", got == want, got)
    for xff in ("evil\ntext", "not-an-ip", "", "x" * 2000):
        got = on_login_page(appmod._client_ip, HTTP_X_FORWARDED_FOR=xff)
        check(f"client address: X-Forwarded-For {xff[:20]!r} is not used, the peer's address is",
              got == "127.0.0.1", got[:40])
    got = on_login_page(appmod._client_ip, peer="198.51.100.9", HTTP_X_FORWARDED_FOR="203.0.113.7")
    check("client address: X-Forwarded-For from an untrusted peer is ignored", got == "198.51.100.9", got)

    # --- login `next` behind a path prefix: only a plain path is put in front of the target ---
    got = on_login_page(appmod._safe_next, HTTP_X_FORWARDED_PREFIX="/bifrost")
    check("next: the prefix '/bifrost' is used", got == "/bifrost/maps", got)
    got = on_login_page(appmod._safe_next, HTTP_X_FORWARDED_PREFIX="/a/../b")
    check("next: the prefix '/a/../b' is a plain path (segments of letters and dots) and is used",
          got == "/a/../b/maps", got)
    for prefix in ("//evil.example", "/x\\y", "https://evil.example", "/a?b"):
        got = on_login_page(appmod._safe_next, HTTP_X_FORWARDED_PREFIX=prefix)
        check(f"next: the prefix {prefix!r} is not used", got == "/maps", got)

    # --- a failed login with a forwarded text that is not an address counts under the real address ---
    with db.config() as cx:
        cx.execute("DELETE FROM rate_event WHERE bucket LIKE %s", ("login:user:%",))
        cx.commit()
    with db.cursor() as c:
        c.execute("SELECT coalesce(max(id), 0) AS n FROM log_event")
        last = c.fetchone()["n"]
    lcl = appmod.app.test_client()
    with lcl.session_transaction() as s:
        s["csrf"] = "t"
    try:
        r = lcl.post("/login", data={"username": "citest-nobody", "password": "citest-wrong-pass"},
                     headers={"X-CSRFToken": "t"}, environ_overrides={"HTTP_X_FORWARDED_FOR": "not-an-ip"})
        with db.cursor() as c:
            c.execute("SELECT bucket FROM rate_event WHERE bucket LIKE %s", ("login:user:%",))
            buckets = [row["bucket"] for row in c.fetchall()]
            c.execute("SELECT count(*) AS n FROM app_session WHERE strpos(ip, %s) > 0", ("not-an-ip",))
            sessions_with_text = c.fetchone()["n"]
            c.execute("SELECT count(*) AS n FROM log_event WHERE id > %s AND strpos(message, %s) > 0",
                      (last, "not-an-ip"))
            logs_with_text = c.fetchone()["n"]
        check("login: a failed login with X-Forwarded-For 'not-an-ip' counts under the client's address",
              r.status_code == 401 and buckets == ["login:user:127.0.0.1"], (r.status_code, buckets))
        check("login: no session or log row holds the forwarded text", sessions_with_text == 0 and logs_with_text == 0,
              (sessions_with_text, logs_with_text))
    finally:
        with db.config() as cx:
            cx.execute("DELETE FROM rate_event WHERE bucket LIKE %s", ("login:user:%",))
            cx.commit()

    # --- hostile text in names is escaped ---
    import maps
    with db.config() as cx:
        hid = cx.execute("INSERT INTO host (name, address, snmp_community) VALUES (%s,'192.0.2.99','public') "
                         "RETURNING id", (HOSTILE,)).fetchone()["id"]
        cx.commit()
    mid = maps._make_map(HOSTILE, [hid])
    try:
        for url, what in (("/admin", "host name on the admin page"), ("/maps", "map name in the map list"),
                          (f"/maps/{mid}/edit", "names in the map editor")):
            body = cl.get(url, follow_redirects=True).get_data(as_text=True)
            check(f"escaped: {what}", HOSTILE not in body and "&lt;img src=x onerror=alert(1)&gt;" in body
                  or (HOSTILE not in body and "\\u003cimg" in body), url)
    finally:
        with db.config() as cx:
            cx.execute("DELETE FROM composer.map WHERE id=%s OR draft_of=%s", (mid, mid))
            cx.execute("DELETE FROM host WHERE id=%s", (hid,))
            cx.commit()

    # --- graph period as dates: a usable period gives data, anything else a 400 that says why ---
    with db.config() as cx:
        row = cx.execute("SELECT id FROM interface ORDER BY id LIMIT 1").fetchone()
    iid = row["id"] if row else 1               # an unknown interface is an empty graph, not an error
    today, now = date.today(), time.time()
    first, last = (today - timedelta(days=3)).isoformat(), (today - timedelta(days=1)).isoformat()
    ahead = (today + timedelta(days=2)).isoformat()   # two days ahead: the future in every time zone
    zoom = f"from={now - 7200:.0f}&to={now:.0f}"
    for label, base, keys in (("history", f"/api/history?interface={iid}&", ("t", "series", "resolution")),
                              ("main graph", "/api/main?", ("t", "series"))):
        def get(query):
            return cl.get(base + query)

        def refused(name, query, error):
            r = get(query)
            body = r.get_json(silent=True) or {}
            check(f"period, {label}: {name} → 400 {error}",
                  r.status_code == 400 and body.get("error") == error and body.get("msg"),
                  (r.status_code, body))

        def answered(name, query, frm=None, to=None):
            r = get(query)
            body = r.get_json(silent=True) or {}
            inside = frm is None or all(frm <= t <= to for t in body.get("t", []))
            check(f"period, {label}: {name} → 200 with the graph",
                  r.status_code == 200 and all(k in body for k in keys) and inside,
                  (r.status_code, list(body), None if inside else "points outside the window"))

        refused("a start date that is not a date", "d_from=yesterday", "bad_date")
        refused("an impossible start date", "d_from=2026-02-30", "bad_date")
        refused("an end date that is not a date", f"d_from={first}&d_to=%27%3B--", "bad_date")
        refused("an end date before the start date", f"d_from={last}&d_to={first}", "bad_period")
        refused("a period in the future", f"d_from={ahead}&d_to={ahead}", "bad_period")
        refused("a start date in the future without an end date", f"d_from={ahead}", "bad_period")
        refused("a zoom window that cannot be used falls back to the dates",
                f"from=abc&to=def&d_from={ahead}", "bad_period")
        refused("an end date without a start date", f"d_to={last}", "bad_date")
        refused("a zoom window of eleven years", f"from={now - 11 * 365 * 86400:.0f}&to={now:.0f}",
                "bad_period")
        refused("a period of eleven years", "d_from=2009-01-01&d_to=2019-12-31", "bad_period")
        answered("a period of whole days", f"d_from={first}&d_to={last}",
                 now - 5 * 86400, now)
        answered("a single day without an end date", f"d_from={last}")
        answered("a single day with an empty end date", f"d_from={last}&d_to=")
        answered("a period that ends after today", f"d_from={first}&d_to={ahead}")
        answered("a period of exactly ten years", "d_from=2010-01-01&d_to=2019-12-31")
        answered("no period at all", "range=36h")
        answered("a zoom window wins over the dates", f"{zoom}&d_from={ahead}&d_to={first}",
                 now - 7200 - 3600, now)
    # The resolution in the answer shows that the dates decided the window: the default range and a
    # single day read 5-minute data, ten days the hourly aggregate and a year the daily one.
    for name, days, code in (("one day", 1, "5min"), ("ten days", 10, "1h"), ("a year", 365, "1d")):
        start = (today - timedelta(days=days)).isoformat()
        r = cl.get(f"/api/history?interface={iid}&d_from={start}&d_to={last}")
        body = r.get_json(silent=True) or {}
        check(f"period, history: a period of {name} gives the resolution {code}",
              r.status_code == 200 and body.get("res_code") == code, (r.status_code, body.get("res_code")))
    r = cl.get(f"/api/history?interface={iid}&date={last}")
    check("period, history: the single-day `date` parameter → 200 with the graph",
          r.status_code == 200 and "series" in (r.get_json(silent=True) or {}), r.status_code)
    r = cl.get(f"/api/history?interface={iid}&date=yesterday")
    check("period, history: a `date` that is not a date → 400 bad_date",
          r.status_code == 400 and (r.get_json(silent=True) or {}).get("error") == "bad_date", r.status_code)

    # --- passwords: the rule holds wherever one is chosen ---
    import acl
    import auth
    H = {"X-CSRFToken": "t"}
    user_pw, admin_pw = "citest-pass12", "citest-admin-pass16"      # 13 and 19 allowed characters
    refused = {"too short": "abc-123", "too long": "a" * 65, "with a space": "citest pass 123",
               "with a letter outside A-Z": "citestp\u00e5ss12345", "with a currency sign": "citest$pass12345",
               "with a character that is not on the list": "citest?pass12345"}
    admin_gid = acl.get_group_by_name("admin")["id"]
    saved = {k: setting(k) for k in ("admin_pw_hash", "admin_must_change")}

    def forget_attempts():                               # the password-change throttle counts per address
        with db.config() as cx:
            cx.execute("DELETE FROM rate_event WHERE bucket LIKE %s", ("pwchg:%",))
            cx.commit()

    def as_user(name):
        import sessions as srv
        u = auth.get_user_by_name(name)
        ucl = appmod.app.test_client()
        sid = srv.create("user", u["id"], 3600, ua="citest", ip="127.0.0.1")
        with ucl.session_transaction() as s:
            s["uid"], s["uname"], s["login_at"] = u["id"], u["username"], int(time.time())
            s["csrf"], s["sid"] = "t", sid
        return ucl

    def exists(name):
        return auth.get_user_by_name(name) is not None

    def pw_hash(name):
        return auth.get_user_by_name(name)["pw_hash"]

    try:
        forget_attempts()
        for i, (what, pw) in enumerate(refused.items()):
            cl.post("/admin/users", data={"username": f"citest-pw-{i}", "password": pw}, headers=H)
            check(f"password, new user: {what} → refused", not exists(f"citest-pw-{i}"))
        cl.post("/admin/users", data={"username": "citest-pw-user", "password": user_pw}, headers=H)
        check("password, new user: one that follows the rule → created", exists("citest-pw-user"))
        cl.post("/admin/users", data={"username": "citest-pw-adm", "password": user_pw, "group_id": admin_gid},
                headers=H)
        check("password, new admin: long enough for a user only → refused", not exists("citest-pw-adm"))
        cl.post("/admin/users", data={"username": "citest-pw-adm", "password": admin_pw, "group_id": admin_gid},
                headers=H)
        check("password, new admin: long enough for an admin → created", exists("citest-pw-adm"))

        uid, aid = auth.get_user_by_name("citest-pw-user")["id"], auth.get_user_by_name("citest-pw-adm")["id"]
        before = pw_hash("citest-pw-user")
        for what, pw in refused.items():
            cl.post(f"/admin/users/{uid}/password", data={"password": pw}, headers=H)
            check(f"password, set for a user: {what} → refused", pw_hash("citest-pw-user") == before)
        cl.post(f"/admin/users/{uid}/password", data={"password": user_pw + "-new"}, headers=H)
        check("password, set for a user: one that follows the rule → stored", pw_hash("citest-pw-user") != before)
        before = pw_hash("citest-pw-adm")
        cl.post(f"/admin/users/{aid}/password", data={"password": user_pw}, headers=H)
        check("password, set for an admin: long enough for a user only → refused", pw_hash("citest-pw-adm") == before)
        cl.post(f"/admin/users/{aid}/password", data={"password": admin_pw + "-new"}, headers=H)
        check("password, set for an admin: long enough for an admin → stored", pw_hash("citest-pw-adm") != before)

        # a user changes their own password: the group decides the shortest length
        current, before = user_pw + "-new", pw_hash("citest-pw-user")
        ucl = as_user("citest-pw-user")
        bad = "citest pass 123"
        ucl.post("/account", data={"current": current, "new": bad, "new2": bad}, headers=H)
        check("password, own: with a space → refused", pw_hash("citest-pw-user") == before)
        ucl.post("/account", data={"current": current, "new": user_pw, "new2": user_pw}, headers=H)
        check("password, own: one that follows the rule → stored", pw_hash("citest-pw-user") != before)
        current, before = admin_pw + "-new", pw_hash("citest-pw-adm")
        acl_ = as_user("citest-pw-adm")
        acl_.post("/account", data={"current": current, "new": user_pw, "new2": user_pw}, headers=H)
        check("password, an admin's own: long enough for a user only → refused", pw_hash("citest-pw-adm") == before)
        acl_.post("/account", data={"current": current, "new": admin_pw, "new2": admin_pw}, headers=H)
        check("password, an admin's own: long enough for an admin → stored", pw_hash("citest-pw-adm") != before)

        auth.set_admin_pw(admin_pw)                      # a known shared admin password to change from
        for what, pw in (("15 characters", "citest-admin-15"), ("with a space", "citest admin pass 16")):
            r = cl.post("/admin/password", data={"current": admin_pw, "new": pw, "new2": pw}, headers=H)
            check(f"password, shared admin password: {what} → refused",
                  'class="err"' in r.get_data(as_text=True) and auth.check_admin_pw(admin_pw))
        new = admin_pw + "-new"
        r = cl.post("/admin/password", data={"current": admin_pw, "new": new, "new2": new}, headers=H)
        check("password, shared admin password: one that follows the rule → stored",
              'class="ok"' in r.get_data(as_text=True) and auth.check_admin_pw(new))

        # the forced change: nothing else is reachable until a password that follows the rule is chosen
        auth.set_admin_pw(new, must_change=True)
        r = cl.get("/admin")
        check("password, forced change: the admin page leads to the change",
              r.status_code == 302 and "/force-change" in r.headers.get("Location", ""), r.status_code)
        cl.post("/admin/force-change", data={"new": "citest-admin-15", "new2": "citest-admin-15"}, headers=H)
        check("password, forced change: 15 characters → refused", auth.admin_must_change() and auth.check_admin_pw(new))
        cl.post("/admin/force-change", data={"new": admin_pw, "new2": admin_pw}, headers=H)
        check("password, forced change: one that follows the rule → stored, and the admin page opens",
              not auth.admin_must_change() and auth.check_admin_pw(admin_pw) and cl.get("/admin").status_code == 200)

        # a password set from the command line is logged, the password itself never; setting the shared
        # admin password ends every break-glass session, so the admin client is not used after this
        import argparse
        import manage
        cli_pw = "citest-cli-pass-17"
        with db.cursor() as c:
            c.execute("SELECT coalesce(max(id), 0) AS n FROM log_event")
            last = c.fetchone()["n"]
        prompt = manage._prompt_pw
        manage._prompt_pw = lambda label, admin=False: cli_pw
        try:
            manage.cmd_reset_user(argparse.Namespace(username="citest-pw-user"))
            manage.cmd_set_admin(argparse.Namespace())
        finally:
            manage._prompt_pw = prompt
        with db.cursor() as c:
            c.execute("SELECT message FROM log_event WHERE logger='bifrost.manage' AND id > %s", (last,))
            lines = {r["message"] for r in c.fetchall()}
            c.execute("SELECT count(*) AS n FROM log_event WHERE strpos(message, %s) > 0", (cli_pw,))
            leaked = c.fetchone()["n"]
        check("password, command line: a user's reset is logged",
              f"user password reset from the command line: id={uid} 'citest-pw-user'" in lines, lines)
        check("password, command line: the shared admin password is logged",
              "admin password set from the command line (all break-glass sessions revoked)" in lines, lines)
        check("password, command line: the password is in no log line", leaked == 0, leaked)
    finally:
        for key, value in saved.items():                 # the shared admin password as it was
            if value is not None:
                auth.set_setting(key, value)
        with db.config() as cx:
            cx.execute("DELETE FROM app_user WHERE username LIKE %s", ("citest-pw-%",))
            cx.commit()
        forget_attempts()

    failed = [(n, d) for n, ok, d in RESULTS if not ok]
    for n, ok, d in RESULTS:
        print(f"  [{'PASS' if ok else 'FAIL'}] {n}" + (f" ({d})" if d and not ok else ""))
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} PASS")
    if failed:
        sys.exit(1)


if __name__ == "__main__":
    run()
