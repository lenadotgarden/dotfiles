#!/usr/bin/env python3
"""Last.fm -> Koito. Premier passage = import de tout l'historique (par lots,
reprenable), ensuite = synchro incrémentale (appelée par un timer).

Env : LASTFM_USER, LASTFM_API_KEY, KOITO_URL, KOITO_PASSWORD_FILE,
      KOITO_USER (défaut admin), STATE_DIR, DRY_RUN=1 (ne soumet rien).
"""
import json, os, sys, time, urllib.parse, urllib.request, http.cookiejar

USER = os.environ["LASTFM_USER"]
KEY = os.environ["LASTFM_API_KEY"]
KOITO = os.environ.get("KOITO_URL", "http://172.30.0.1:4110").rstrip("/")
STATE_DIR = os.environ.get("STATE_DIR", ".")
DRY = os.environ.get("DRY_RUN") == "1"
STATE_FILE = os.path.join(STATE_DIR, "state.json")
TOKEN_FILE = os.path.join(STATE_DIR, "koito-token")
PAGE = 200


def log(*a):
    print(*a, flush=True)


def load_state():
    try:
        with open(STATE_FILE) as f:
            return json.load(f)
    except FileNotFoundError:
        return {}


def save_state(s):
    tmp = STATE_FILE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(s, f)
    os.replace(tmp, STATE_FILE)


def lastfm(**params):
    params.update(method="user.getrecenttracks", user=USER, api_key=KEY,
                  format="json", limit=PAGE)
    url = "https://ws.audioscrobbler.com/2.0/?" + urllib.parse.urlencode(params)
    for attempt in range(5):
        try:
            with urllib.request.urlopen(url, timeout=60) as r:
                return json.load(r)
        except Exception as e:  # 429/5xx/réseau : on retente
            log("lastfm retry", attempt, e)
            time.sleep(5 * (attempt + 1))
    raise SystemExit("Last.fm injoignable")


def koito_token():
    if os.path.exists(TOKEN_FILE):
        return open(TOKEN_FILE).read().strip()
    pw = open(os.environ["KOITO_PASSWORD_FILE"]).read().strip()
    jar = http.cookiejar.CookieJar()
    op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))

    def call(method, path, body=None):
        req = urllib.request.Request(
            KOITO + path, method=method,
            data=json.dumps(body).encode() if body is not None else None,
            headers={"Content-Type": "application/json"})
        with op.open(req, timeout=30) as r:
            raw = r.read()
            return json.loads(raw) if raw else None

    call("POST", "/apis/web/v1/login",
         {"username": os.environ.get("KOITO_USER", "admin"), "password": pw,
          "remember_me": False})
    keys = call("GET", "/apis/web/v1/user/apikeys") or []
    if not keys:
        keys = [call("POST", "/apis/web/v1/user/apikeys", {"label": "lastfm-sync"})]
    token = keys[0].get("key") or keys[0].get("Key")
    with open(TOKEN_FILE, "w") as f:
        f.write(token)
    os.chmod(TOKEN_FILE, 0o600)
    return token


def to_listen(t):
    if t.get("@attr", {}).get("nowplaying"):
        return None
    ts = int((t.get("date") or {}).get("uts") or 0)
    if not ts:
        return None
    artist = t["artist"]["#text"]
    meta = {"artist_name": artist, "track_name": t["name"]}
    album = (t.get("album") or {}).get("#text")
    if album:
        meta["release_name"] = album
    info = {"submission_client": "garden lastfm-sync"}
    if t.get("mbid"):
        info["recording_mbid"] = t["mbid"]
    if t["artist"].get("mbid"):
        info["artist_mbids"] = [t["artist"]["mbid"]]
    if (t.get("album") or {}).get("mbid"):
        info["release_mbid"] = t["album"]["mbid"]
    meta["additional_info"] = info
    return {"listened_at": ts, "track_metadata": meta}


def submit(listens):
    if not listens or DRY:
        return
    token = koito_token()
    req = urllib.request.Request(
        KOITO + "/apis/listenbrainz/1/submit-listens", method="POST",
        data=json.dumps({"listen_type": "import", "payload": listens}).encode(),
        headers={"Content-Type": "application/json",
                 "Authorization": "Token " + token})
    # les nouveaux artistes/albums passent par MusicBrainz (1 req/s) : on attend
    with urllib.request.urlopen(req, timeout=1800) as r:
        r.read()


def listens_of(data):
    tracks = data.get("recenttracks", {}).get("track", [])
    if isinstance(tracks, dict):
        tracks = [tracks]
    return [l for l in map(to_listen, tracks) if l]


def main():
    state = load_state()
    if "last_ts" not in state:
        # Import complet : du plus récent au plus ancien, avec `to` comme curseur
        # (les pages bougent si on scrobble pendant l'import).
        if "start" not in state:
            state["start"] = int(time.time())
            state["to"] = state["start"]
            save_state(state)
        total = 0
        while True:
            data = lastfm(to=state["to"], page=1)
            ls = listens_of(data)
            if not ls:
                break
            submit(ls)
            total += len(ls)
            state["to"] = min(l["listened_at"] for l in ls) - 1
            save_state(state)
            log(f"import: +{len(ls)} (total {total}, reste ~{data['recenttracks']['@attr'].get('total')})")
        state["last_ts"] = state["start"]
        save_state(state)
        log("import terminé:", total, "écoutes")
        return

    page, newest, total = 1, state["last_ts"], 0
    while True:
        data = lastfm(**{"from": state["last_ts"] + 1, "page": page})
        ls = listens_of(data)
        if ls:
            submit(ls)
            total += len(ls)
            newest = max(newest, max(l["listened_at"] for l in ls))
        pages = int(data.get("recenttracks", {}).get("@attr", {}).get("totalPages", 1) or 1)
        if page >= pages:
            break
        page += 1
    if newest != state["last_ts"] and not DRY:
        state["last_ts"] = newest
        save_state(state)
    log(f"sync: {total} nouvelles écoutes")


if __name__ == "__main__":
    main()
