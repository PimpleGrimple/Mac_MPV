import json, logging, os, re, shutil, sys, tempfile
from babelfish import Language
from subliminal import scan_video, refine, save_subtitles, compute_score
from subliminal.core import ProviderPool
from subliminal.extensions import get_default_providers
from subliminal.score import get_scores
from subliminal.video import Movie, Video

req = json.loads(sys.argv[1])
log, failed = [], set()

class Capture(logging.Handler):
    def emit(self, record):
        msg = record.getMessage().splitlines()[0]
        if "improperly terminated" in msg:
            return
        log.append(msg[:160])
        m = re.search(r"[Pp]rovider (\w+)", msg)
        if m:
            failed.add(m.group(1))

logger = logging.getLogger("subliminal")
logger.addHandler(Capture(level=logging.ERROR))
logger.propagate = False

languages = {Language.fromietf(req["lang"])}
primary = req["primary"]
others = [p for p in get_default_providers() if p != primary]

vague = False

def make_video():
    global vague
    stem = os.path.splitext(os.path.basename(req["source"]))[0]
    try:
        if req["is_file"]:
            # guessit borrows the folder name; trust that only for "S01E05.mkv"-style files
            try:
                Video.fromname(os.path.basename(req["source"]))
            except Exception:
                if not re.search(r"[Ss]\d+[Ee]\d+", stem):
                    vague = True
                    log.append("file name says nothing about the title")
            v = scan_video(req["source"])
            # If the filename puts [S05-E02] before the title inside a generic folder
            # (e.g. Downloads/[S05-E02] Black Clover.mkv), guessit puts the folder name
            # in v.series and the actual show name in v.title.
            if getattr(v, "series", None) and getattr(v, "title", None):
                low_stem = stem.lower()
                if v.series.lower() not in low_stem and v.title.lower() in low_stem:
                    v.series, v.title = v.title, None
            return refine(v, refiners=["hash"], providers=[primary] + others, languages=languages) or v
        return Video.fromname(req["source"])
    except Exception as e:  # names like 1080p.mkv or S01E05.mkv cannot be parsed
        vague = True
        log.append(f"name not understood ({type(e).__name__}), searching the plain name")
        return Movie(req["source"], stem)

video = make_video()
top = get_scores(video)["hash"]

def name(s):
    return getattr(s, "filename", None) or getattr(s, "movie_release_name", None) or str(s.subtitle_id)

def score(s):
    return compute_score(s, video) * 100 // top

def search(pool):
    subs = pool.list_subtitles(video, languages)
    failed.update(pool.discarded_providers)
    log.append(f"{', '.join(pool.providers)}: {len(subs)} results")
    return sorted(subs, key=lambda s: (name(s).lower().endswith((".ass", ".ssa")), score(s)), reverse=True)

def save(pool, sub):
    if not pool.download_subtitle(sub) or not sub.content:
        log.append(f"{sub.provider_name}: download failed for {name(sub)}"[:160])
        return None
    with tempfile.TemporaryDirectory() as tmp:
        if not save_subtitles(video, [sub], directory=tmp, encoding="utf-8"):
            return None
        saved = os.listdir(tmp)[0]
        stem, ext = os.path.splitext(saved)
        final = os.path.splitext(req["out_name"])[0] + os.path.splitext(stem)[1] + ext
        for d in req["dirs"]:
            try:
                os.makedirs(d, exist_ok=True)
                return shutil.move(os.path.join(tmp, saved), os.path.join(d, final))
            except OSError:
                pass

res = {}
if req["mode"] == "list":
    res["items"] = []
    for group in ([primary], others):
        with ProviderPool(providers=group) as pool:
            res["items"] += [{"id": str(s.subtitle_id), "provider": s.provider_name, "score": score(s),
                              "hi": bool(s.hearing_impaired), "name": name(s)} for s in search(pool)]
elif req["mode"] == "get":
    with ProviderPool(providers=[req["provider"]]) as pool:
        sub = next((s for s in search(pool) if str(s.subtitle_id) == req["id"]), None)
        res["path"] = sub and save(pool, sub)
elif vague:  # never auto-download a guess for a meaningless name
    res["error"] = "file name too vague: press Q and type the title"
else:
    for group in ([primary], others):
        with ProviderPool(providers=group) as pool:
            for s in search(pool):
                if score(s) >= req["min_score"] and (path := save(pool, s)):
                    res["path"] = path
                    break
        if res.get("path"):
            break

got = res.get("path") or res.get("items")
if not got and failed:
    everyone = failed >= {primary, *others}
    res["error"] = ("offline? every provider failed" if everyone
                    else "no answer from " + ", ".join(sorted(failed)))
res["log"] = log[-10:]
print(json.dumps(res))
