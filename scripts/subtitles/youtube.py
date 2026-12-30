import json, os, shlex, shutil, subprocess, sys, tempfile

req = json.loads(sys.argv[1])
code, log, errors = req["lang"], [], []

def login_args():
    # keep only the sign-in options from the yt-dlp config; its --sub-langs etc. are ignored
    keep = []
    for conf in ("~/.config/yt-dlp/config", "~/.config/yt-dlp.conf", "~/yt-dlp.conf"):
        try:
            with open(os.path.expanduser(conf), encoding="utf-8") as f:
                for line in f:
                    words = shlex.split(line, comments=True)
                    if words and words[0] in ("--cookies", "--cookies-from-browser"):
                        keep += [words[0]] + [os.path.expanduser(w) for w in words[1:2]]
        except OSError:
            continue
        break
    return keep

def yt_dlp(*args):
    exe = shutil.which("yt-dlp") or next((x for x in ("/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp",
          os.path.expanduser("~/.local/bin/yt-dlp")) if os.path.exists(x)), None)
    if not exe:
        errors.append("yt-dlp not found")
        return None
    r = subprocess.run([exe, "--ignore-config", *login_args(), "--no-playlist", "--skip-download", *args],
                       capture_output=True, text=True)
    bad = [l for l in r.stderr.splitlines() if l.startswith("ERROR") or "Unable to download" in l]
    if bad:
        errors.append(bad[-1][:160])
        log.append(bad[-1][:160])
    return None if r.returncode else r.stdout

def tracks(fresh=False):
    out = None
    if req.get("info_file") and not fresh:
        with open(req["info_file"], encoding="utf-8") as f:
            out = f.read()
        log.append("using mpv's video info")
    else:
        log.append("asking yt-dlp for video info")
        out = yt_dlp("-J", req["url"])
    if not out:
        return "", {}, []
    info, found = json.loads(out), []
    for kind, field, flag in (("uploader", "subtitles", "--write-subs"),
                              ("auto-generated", "automatic_captions", "--write-auto-subs")):
        have = info.get(field) or {}
        keys = [k for k in have if k == code or k.startswith(code + "-")]
        keys.sort(key=lambda k: (k != code + "-orig", k != code))
        if keys:
            found.append((kind, keys[0], flag))
    log.append("caption tracks: " + (", ".join(f"{k} {key}" for k, key, _ in found) or "none"))
    return out, info, found

def stamp(ms):
    h, ms = divmod(ms, 3600000)
    m, ms = divmod(ms, 60000)
    s, ms = divmod(ms, 1000)
    return f"{h:02}:{m:02}:{s:02},{ms:03}"

def save(info, track):
    _, key, flag = track
    with tempfile.TemporaryDirectory() as tmp:
        with open(os.path.join(tmp, "info.json"), "w", encoding="utf-8") as f:
            f.write(info)
        yt_dlp("--load-info-json", os.path.join(tmp, "info.json"), flag, "--sub-langs", key,
               "--sub-format", "json3", "-o", os.path.join(tmp, "yt"))
        path = os.path.join(tmp, f"yt.{key}.json3")
        if not os.path.exists(path):
            return None
        with open(path, encoding="utf-8") as f:
            events = json.load(f).get("events", [])
    cues = []
    for e in events:
        text = "".join(x.get("utf8", "") for x in e.get("segs", [])).strip()
        if text:
            cues.append((e["tStartMs"], e["tStartMs"] + e.get("dDurationMs", 2000), text))
    # rolling auto captions overlap: end each cue when the next starts
    body = "".join(
        f"{i + 1}\n{stamp(a)} --> {stamp(min(b, cues[i + 1][0]) if i + 1 < len(cues) else b)}\n{t}\n\n"
        for i, (a, b, t) in enumerate(cues))
    if not body:
        return None
    name = f"{os.path.splitext(req['out_name'])[0]}.{code}.srt"
    for d in req["dirs"]:
        try:
            os.makedirs(d, exist_ok=True)
            with open(os.path.join(d, name), "w", encoding="utf-8") as f:
                f.write(body)
            return os.path.join(d, name)
        except OSError:
            pass
    errors.append("could not write the subtitle file")

def fetch(info, found):
    for t in found:
        path = save(info, t)
        if path:
            return path
    if any("429" in e for e in errors):
        errors.append("YouTube is rate limiting (HTTP 429): wait a while and retry")
    elif req.get("info_file") and found:
        log.append("mpv's links failed, looking the video up again")
        errors.clear()
        wanted = {t[:2] for t in found}
        info, _, found = tracks(fresh=True)
        for t in found:
            if t[:2] in wanted and (path := save(info, t)):
                return path

res = {}
info, meta, found = tracks()
if req["mode"] == "list":
    res["items"] = [{"kind": k, "key": key} for k, key, _ in found]
else:
    spoken = info and (meta.get("language") or next(
        (k for k in (meta.get("automatic_captions") or {}) if k.endswith("-orig")), ""))
    if req["mode"] == "auto" and req.get("skip_native") and (spoken or "").split("-")[0] == code:
        res["native"] = True
    else:
        if req["mode"] == "get":
            found = [t for t in found if t[1] == req["key"]]
        res["path"] = fetch(info, found)
if not res.get("path") and errors:
    res["error"] = errors[-1]
res["log"] = log
print(json.dumps(res))
