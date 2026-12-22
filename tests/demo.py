"""Use the normal API role and synthetic verified subjects. Roll back every change."""
import demo
from config import settings
from tests.lifecycle import exercise, fixture


def run(client):
    assert settings.demo_enabled
    platform, people, west, _, _, key, personal = client.portal.call(fixture)

    def call(path, body=None, user="Admin", code=200, group=demo.WORKSPACE, generation=None):
        headers = {"Authorization": "Bearer " + user, "X-Group-Id": str(group)}
        if generation:
            headers["X-Demo-Generation"] = generation
        response = client.post("/api/" + path, headers=headers, json=body or {})
        assert response.status_code == code, (path, code, response.status_code, response.text[:160])
        return response.json()

    status = call("demo/status")
    rev = status["generation"]
    assert status["can_reset"] and not status["pending"]
    assert not call("demo/status", user="Member")["can_reset"]
    call("demo/join", user=key, code=403)
    call("demo/join", user=personal, code=403)
    call("catalog/items/list", user="Member", code=403)
    for _ in range(2):
        assert call("demo/join", {"role": "manager"}, user="Member")["group_id"] == str(demo.WORKSPACE)
    call("catalog/items/list", user="Member")
    call("catalog/items/create", {"name":"Fake"}, user="Member", generation=rev, code=403)
    call("demo/reset", user="Member", generation=rev, code=403)
    call("demo/reset", group=platform, generation=rev, code=403)
    call("users/delete-group", code=403)
    call("catalog/elements/delete", {"element_id":str(demo.MANIFEST)}, generation=rev, code=403)
    call("catalog/items/create", {"name":"Old"}, generation="stale", code=409)
    call("catalog/items/create", {"name":"Missing"}, code=409)
    call("catalog/items/create", {"name":"Watch"}, generation=rev, code=201)
    call("demo/reset", generation=rev, code=202)
    assert call("demo/status")["pending"]
    call("demo/reset", generation=rev, code=409)
    call("catalog/items/create", {"name":"Late"}, generation=rev, code=409)
    call("catalog/items/create", {"name":"Private"}, group=west, code=201)
    print("PASS normal IAM, opt-in Member, key denial, reset authority, manifest, stale and pending writes")


if __name__ == "__main__":
    exercise(run)
