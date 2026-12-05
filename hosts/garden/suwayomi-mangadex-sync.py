#!/usr/bin/env python3
"""Suwayomi -> MangaDex : pousse les chapitres lus vers MangaDex (marqueurs de lecture).

Suwayomi n'a pas de tracker MangaDex. Ce script interroge l'API GraphQL de
Suwayomi, repère les manga de la source MangaDex (url /manga/<uuid>, chapitres
/chapter/<uuid>) et envoie à MangaDex les chapitres lus qu'il n'a pas encore
envoyés (POST /manga/{id}/read). Sens unique, "lu" seulement (jamais "non lu").

Env : SUWAYOMI_URL, SUWAYOMI_USER, SUWAYOMI_PASSWORD, STATE_DIR,
      MANGADEX_CLIENT_ID, MANGADEX_CLIENT_SECRET, MANGADEX_USERNAME, MANGADEX_PASSWORD
"""
import base64
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

SW = os.environ.get("SUWAYOMI_URL", "http://172.30.0.1:4570").rstrip("/")
SW_USER = os.environ.get("SUWAYOMI_USER", "")
SW_PASS = os.environ.get("SUWAYOMI_PASSWORD", "")
STATE = os.path.join(os.environ.get("STATE_DIR", "/var/lib/suwayomi-mangadex-sync"), "pushed.json")
MD_API = "https://api.mangadex.org"
MD_AUTH = "https://auth.mangadex.org/realms/mangadex/protocol/openid-connect/token"
BATCH = 100  # le corps est limité à 10 Ko côté MangaDex (~45 octets par id)


def log(*a):
    print(*a, flush=True)


def http(url, data=None, headers=None, method=None, timeout=60):
    req = urllib.request.Request(url, data=data, headers=headers or {}, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or b"{}")


def gql(query, variables=None):
    h = {"Content-Type": "application/json"}
    if SW_USER:
        h["Authorization"] = "Basic " + base64.b64encode(f"{SW_USER}:{SW_PASS}".encode()).decode()
    body = json.dumps({"query": query, "variables": variables or {}}).encode()
    out = http(SW + "/api/graphql", body, h)
    if out.get("errors"):
        raise RuntimeError(out["errors"])
    return out["data"]


def md_token():
    form = urllib.parse.urlencode({
        "grant_type": "password",
        "username": os.environ["MANGADEX_USERNAME"],
        "password": os.environ["MANGADEX_PASSWORD"],
        "client_id": os.environ["MANGADEX_CLIENT_ID"],
        "client_secret": os.environ["MANGADEX_CLIENT_SECRET"],
    }).encode()
    return http(MD_AUTH, form, {"Content-Type": "application/x-www-form-urlencoded"})["access_token"]


def uuid_of(url):
    # "/manga/<uuid>" ou "/chapter/<uuid>"
    return url.rstrip("/").rsplit("/", 1)[-1]


QUERY = """
query($after: Cursor) {
  mangas(first: 50, after: $after, condition: {inLibrary: true}) {
    nodes {
      id title url
      source { displayName }
      chapters { nodes { url isRead } }
    }
    pageInfo { hasNextPage endCursor }
  }
}
"""


def library():
    after = None
    while True:
        d = gql(QUERY, {"after": after})["mangas"]
        yield from d["nodes"]
        if not d["pageInfo"]["hasNextPage"]:
            return
        after = d["pageInfo"]["endCursor"]


def main():
    need = ("MANGADEX_CLIENT_ID", "MANGADEX_CLIENT_SECRET", "MANGADEX_USERNAME", "MANGADEX_PASSWORD")
    if not all(os.environ.get(k) for k in need):
        log("identifiants MangaDex absents (mangadex.env) : rien à faire")
        return 0

    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    try:
        pushed = json.load(open(STATE))
    except (OSError, ValueError):
        pushed = {}

    todo = []  # (manga_uuid, titre, [chapter_uuid])
    for m in library():
        if (m.get("source") or {}).get("displayName", "").lower() != "mangadex":
            continue
        mu = uuid_of(m["url"])
        done = set(pushed.get(mu, []))
        new = [uuid_of(c["url"]) for c in m["chapters"]["nodes"] if c["isRead"] and uuid_of(c["url"]) not in done]
        if new:
            todo.append((mu, m["title"], new))

    if not todo:
        log("rien de nouveau à envoyer")
        return 0

    token = md_token()
    h = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
    sent = 0
    for mu, title, chs in todo:
        ok = True
        for i in range(0, len(chs), BATCH):
            part = chs[i:i + BATCH]
            try:
                http(f"{MD_API}/manga/{mu}/read", json.dumps({"chapterIdsRead": part}).encode(), h, "POST")
            except urllib.error.HTTPError as e:
                log(f"échec {title} ({mu}) : HTTP {e.code} {e.read()[:200]!r}")
                ok = False
                break
            pushed.setdefault(mu, []).extend(part)
            sent += len(part)
            time.sleep(0.3)  # MangaDex : ~5 req/s max
        if ok:
            log(f"{title} : {len(chs)} chapitre(s) marqué(s) lu(s)")
        json.dump(pushed, open(STATE, "w"))
    log(f"total envoyé : {sent}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
