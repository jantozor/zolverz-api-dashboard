"""Run in the existing development database. The outer transaction always rolls back."""
import time
from unittest.mock import patch

from fastapi.testclient import TestClient

import db
from config import settings
from main import app
from routers import auth
from tests.subscriptions import RUN, TestSession, fixture, start_test


def run(client):
    platform, people, west, east, crew, key, personal_key = client.portal.call(fixture)

    def call(path, body=None, user="Member", expected=200):
        result = client.post("/api/users/" + path, json=body, headers={
            "X-Group-Id": str(platform), "Authorization": "Bearer " + user})
        assert result.status_code == expected, (path, result.status_code, result.text[:200])
        return result.json()

    assert "/api/users/delete" not in app.openapi()["paths"]
    assert call("me/state")["status"] == "active"
    assert call("me/state", user="Manager")["handover"]
    assert call("me/state", user="New")["status"] == "new"
    for credential in (key, personal_key):
        for endpoint in ("state", "export", "export-email"):
            call("me/" + endpoint, user=credential, expected=403)
        call("me/lifecycle", {"action": "deactivate"}, credential, 403)
    doc = call("me/export")
    assert doc["profile"]["id"] == str(people["Member"]) and "key_hash" not in str(doc)
    with patch("routers.account.send_message", return_value=True) as send:
        call("me/export-email", {"email": "wrong@example.test"})
        assert send.call_args.args[0] == doc["profile"]["email"]
    with patch.object(auth.Token, "userinfo", return_value={"sub": RUN+"New", "email_verified": False}):
        call("me/register-again", {"display_name": "New", "confirm_new_account": True}, "New", 403)
    with patch.object(auth.Token, "userinfo", return_value={"sub": RUN+"New", "email_verified": True,
                                                           "email": RUN+"@example.test"}):
        call("me/register-again", {"display_name": "New", "confirm_new_account": True}, "New", 409)
    def action(name):
        return call("me/lifecycle", {"action": name})
    assert action("deactivate")["status"] == "deactivated"
    assert action("request_deletion")["deletion_due_at"]
    assert not action("cancel_deletion")["deletion_due_at"]
    assert action("request_deletion")["deletion_requested_at"]
    assert action("reactivate")["deletion_requested_at"] is None
    target = {"user_id": str(people["Member"]), "action": "suspend"}
    call("moderate", target, "Support", 403)
    call("moderate", target, "Admin")
    assert call("me/state")["status"] == "suspended"
    call("me/export", expected=403)
    call("moderate", {**target, "action": "restore"}, "Admin")
    assert call("me/state")["status"] == "active"
    assert not {"iam.erasures", "iam.retired_logins", "iam.deletion_delivery"} & db.schema.keys()
    print("PASS lifecycle, export address, key denial, moderation, registration checks and private tables")


def exercise(test):
    assert settings.APP_ENV == "development" and settings.ACCESS_MODE == "enforce" and not settings.CREATE_SYSTEM_KEY
    with patch.object(auth, "_verify_jwt", lambda request, token: auth.Token({"sub": RUN + token, "iat": int(time.time())})):
        with TestClient(app) as client:
            pool = db.get_pool()
            conn, transaction = client.portal.call(start_test)
            try:
                with patch.object(db, "get_pool", return_value=TestSession(conn)):
                    test(client)
                    client.portal.call(conn.execute, "SET CONSTRAINTS ALL IMMEDIATE")
            finally:
                client.portal.call(transaction.rollback)
                client.portal.call(pool.release, conn)
                print("Development test rows rolled back.")


if __name__ == "__main__":
    exercise(run)
