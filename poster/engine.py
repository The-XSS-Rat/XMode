#!/usr/bin/env python3
"""Rat Poster engine for X mode. Pure stdlib.

Writing: one Anthropic API call per post (Sonnet; Batch API for posts scheduled ahead).
Posting: post.py, plain Playwright scripts against the posting Chrome. No AI in the browser.
Lessons: one API call a day (Haiku).
Tracking engagement and creating API keys still use Claude Code (`claude -p`) with the
Playwright MCP, and are skipped while the claude CLI is not installed.
See docs/API-SETUP.md, docs/API-USAGE.md and docs/POSTING-SCRIPTS.md.

Data dir: ~/Library/Application Support/XMode/poster/
  queue.json    posts to come          posted.json  posted (one row per platform)
  lessons.json  lesson suggestions     config.json  configuration
  engine.log    log                    secrets-inbox.json  keys the bot made (X mode moves them to Keychain)

Usage: engine.py tick | post <id> | track [--force] | lessons | keys | chrome
"""
import html, json, os, re, shutil, subprocess, sys, time, uuid, fcntl
import urllib.error, urllib.request
from datetime import datetime, timezone, timedelta
from pathlib import Path

DIR = Path.home() / "Library/Application Support/XMode/poster"
DIR.mkdir(parents=True, exist_ok=True)
LOG = DIR / "engine.log"
CHECKPOINTS = [1, 4, 24, 72]  # hours after posting
PLATFORM_CODE = {"x": "X", "linkedin": "LI", "facebook": "FB", "youtube": "YT"}

DEFAULT_CONFIG = {
    "claudePath": "claude",
    "postModel": "opus",
    "trackModel": "sonnet",
    "chromePath": "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "chromeProfileDir": str(Path.home() / "Library/Application Support/XMode/poster/chrome-profile"),
    "cdpPort": 9222,
    "mediaFolder": str(Path.home() / "Library/Application Support/XMode/poster/media"),
    "podiaAdminURL": "https://app.podia.com",
    "platformURLs": {
        "x": "https://x.com/compose/post",
        "linkedin": "https://www.linkedin.com/feed/",
        "facebook": "https://www.facebook.com/TheXSSRat",
        "youtube": "https://www.youtube.com/channel/UCjBhClJ59W4hfUly51i11hg/posts?show_create_dialog=1",
    },
    "profileURLs": {
        "x": "https://x.com/theXSSrat",
        "linkedin": "https://www.linkedin.com/in/wesley-thijs/",
        "facebook": "https://www.facebook.com/TheXSSRat",
        "youtube": "https://www.youtube.com/@TheXSSrat/posts",
    },
    "popularProducts": ["950"],
    "productURLs": {"950": "https://thexssrat.podia.com/950-the-rat-lair-monthly-all-access-every-course-cert-live-and-lab"},
    # Approved facts per product. The Podia sales page sits behind a browser check, so it cannot
    # be read without a browser; these lines are what the writer may say about the product.
    "productFacts": {"950": (
        "Name: 950 The Rat Lair - monthly all-access: every course, cert, live and lab. Never call it Endless.\n"
        "Price: one fixed fee of EUR 69.99 per month, month to month. No coupons, no discounts, no seat limit.\n"
        "Included: every course; the certification tracks CNWPP, CAPIE and CMWAP; the lives (CyberCrusades and "
        "group coaching with Wesley every other Sunday); the labs; RatCTF Premium; the private members Discord; "
        "merch at cost.\n"
        "Coming very soon for members (give no date): the LLM labs (hands-on labs for hacking LLM-powered apps) "
        "and the assignment engine.\n"
        "Every new member can book a 30-minute initiation call with Wesley and leaves with a written plan.")},
    "writeModel": "claude-sonnet-5-5",
    "lessonsModel": "claude-haiku-5-5",
    "maxOutputTokens": 2500,
    "useBatch": True,
    "dryRun": True,
    "defaultPlatforms": ["x", "linkedin", "facebook", "youtube"],
    "couponDiscountPercent": 10,
    "couponValidDays": 14,
    "maxBrowserActions": 80,
    "secretNames": ["ANTHROPIC_API_KEY"],
    "keyTargets": ["Meta (Facebook Page) access token", "LinkedIn developer app", "X API keys", "Podia API key"],
}

# ---------- files ----------

def now():
    return datetime.now(timezone.utc)

def iso(d):
    return d.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

def parse(s):
    return datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)

def load(name, default):
    p = DIR / name
    try:
        return json.loads(p.read_text())
    except Exception:
        return default

def save(name, value):
    p = DIR / name
    tmp = p.with_suffix(".tmp")
    tmp.write_text(json.dumps(value, indent=2, ensure_ascii=False))
    os.replace(tmp, p)

def config():
    c = dict(DEFAULT_CONFIG)
    c.update(load("config.json", {}))
    save("config.json", c)  # writes defaults the first time, keeps edits
    return c

def log(msg):
    line = f"{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}  {msg}"
    with LOG.open("a") as f:
        f.write(line + "\n")
    print(line)

# ---------- claude runner ----------

def mcp_config(c):
    p = DIR / "mcp.json"
    p.write_text(json.dumps({"mcpServers": {"playwright": {
        "command": "npx",
        "args": ["-y", "@playwright/mcp@latest", "--cdp-endpoint", f"http://127.0.0.1:{c['cdpPort']}"]}}}))
    return str(p)

def lessons_text():
    acc = [l["text"] for l in load("lessons.json", []) if l.get("status") == "accepted"]
    return "\n".join(f"- {t}" for t in acc) or "- (none yet)"

def run_claude(prompt, model, c, timeout=1800):
    """Runs one Claude Code job. The job must end with a line `RESULT_JSON: {...}`."""
    if not shutil.which(c["claudePath"]):
        log("claude CLI is not installed: skipped a job that needs it (tracking or keys)")
        return None
    cmd = [c["claudePath"], "-p", prompt, "--model", model,
           "--mcp-config", mcp_config(c),
           "--allowedTools", "mcp__playwright", "Skill", "Read", "Write", "Bash(curl:*)", "Bash(mkdir:*)",
           "--output-format", "text"]
    log(f"claude job start (model {model})")
    t0 = time.time()
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=os.environ.copy())
    except subprocess.TimeoutExpired:
        log("claude job TIMEOUT")
        return None
    log(f"claude job done in {int(time.time()-t0)}s, exit {out.returncode}")
    (DIR / "last-job.txt").write_text(out.stdout + "\n--- stderr ---\n" + out.stderr)
    m = None
    for line in reversed(out.stdout.splitlines()):
        if line.strip().startswith("RESULT_JSON:"):
            m = line.split("RESULT_JSON:", 1)[1].strip()
            break
    if not m:
        log("job returned no RESULT_JSON (see last-job.txt)")
        return None
    try:
        return json.loads(m)
    except Exception as e:
        log(f"bad RESULT_JSON: {e}")
        return None

VOICE = """Write with the /talk-like-a-rat skill if it is available to you. If it is not,
write as Wesley (The XSS Rat, "Uncle Rat"): direct, warm, a bit cheeky, hacker-to-hacker,
short sentences, no hype words, max 2 emojis. Feature Wesley as part of the pitch.
Use ONLY facts you gathered or that are given. Never invent prices, discounts, spot
counts, dates, results or testimonials.
Platform rules: X long-form allowed (Premium). LinkedIn 600-1300 characters.
YouTube Community under 500 characters. FACEBOOK: no links or URLs at all; say how to
find it instead ("search 'The XSS Rat' on Podia", "link in my profile").
Lessons Wesley accepted from earlier posts (follow them):
{lessons}"""

BROWSER_RULES = """You drive Wesley's own Chrome through the playwright MCP tools; he is logged in.
Navigate with page snapshots, not screenshots; take ONE screenshot per post to check the
preview before clicking Post. Wait 3-8 seconds between actions. Use at most {maxa} browser
actions. If you see a captcha, a login form, an "unusual activity" warning, or an upload
fails twice: stop on that platform, never retry, never type passwords, report it.
Before posting, check the profile page ({profiles}) so you never post the same text twice.
Never use platform APIs or paid scheduling tools."""

def post_prompt(item, c):
    platforms = item.get("platforms") or c["defaultPlatforms"]
    day = datetime.now().strftime("%d%m")
    gather = ""
    codes = {}
    if item["kind"] == "sales":
        prod = item.get("product", "")
        codes = {p: f"RAT{re.sub(r'[^A-Za-z0-9]', '', prod)[:8].upper()}-{PLATFORM_CODE[p]}-{day}" for p in platforms}
        gather = f"""SALES POST for Podia product "{prod}".
1. If "{prod}" is a bundle number (800, 801, 900, 906, 907, 910) run /bundle-restock {prod} first.
2. In Podia ({c['podiaAdminURL']}) read the product: title, price, spots left, public URL.
   Download its main image to {c['mediaFolder']}/{item['id']}.jpg (curl the image URL).
   If the product does not exist yet, treat Wesley's instructions below as the product facts.
3. Create one Podia coupon PER PLATFORM so sales can be traced: {json.dumps(codes)}.
   Each: {c['couponDiscountPercent']}% off, only this product, valid {c['couponValidDays']} days.
   Re-open the coupon list and confirm each code exists. A code you could not confirm is
   left out of its post and reported.
4. Each platform's post mentions ITS OWN code once."""
    elif item["kind"] == "share":
        gather = f"""SHARE POST promoting: {item.get('link','')}
Open the link, read the title and main point, save its preview image (or a clean screenshot)
to {c['mediaFolder']}/{item['id']}.png. If the link is a post on X or LinkedIn, quote/repost it
with your text on that platform instead of a new post."""
    else:
        gather = "FREE POST. Use Wesley's text below as the source; keep his meaning, fit each platform."
    imgs = item.get("images") or []
    return f"""You are the Rat Social Poster for The XSS Rat.
{gather}

Wesley's instructions / text:
\"\"\"{item.get('instructions','')}\"\"\"
Images to attach (in order, if any): {json.dumps(imgs)}
Platforms: {json.dumps(platforms)}  Composer/start URLs: {json.dumps({p: c['platformURLs'][p] for p in platforms})}

WRITE: draft every platform's text first, in one go.
{VOICE.format(lessons=lessons_text())}
Self-check: every number in each post appears in the facts; the Facebook text has no http, www or domain names.

POST: one platform at a time.
{BROWSER_RULES.format(maxa=c['maxBrowserActions'], profiles=json.dumps(c['profileURLs']))}
After posting, open the new post and copy its URL.

End your answer with exactly one line:
RESULT_JSON: {{"posts":[{{"platform":"x","posted":true,"url":"...","code":"...","text":"...","error":null}}],"product":{{"title":"...","price":"...","spotsLeft":null,"url":"..."}}}}"""

# ---------- Anthropic API: writing and lessons (no browser, no Claude Code) ----------

API = "https://api.anthropic.com/v1"

WRITER_RULES = """You write social posts for The XSS Rat. Output ONLY one JSON object that maps each
requested platform key to its finished post text, e.g. {"x": "...", "linkedin": "..."}. No commentary.
Each platform gets its own text, written for that platform, not copy-pasted.
Put the link (when one is given) once in every post except Facebook.
A fact you need but were not given is left out, never guessed."""

def api(path, body=None, timeout=180):
    key = os.environ.get("ANTHROPIC_API_KEY")
    if not key:
        raise RuntimeError("ANTHROPIC_API_KEY is not set (Rat Poster > Config > Secrets)")
    url = path if path.startswith("http") else API + path
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method="POST" if data else "GET", headers={
        "x-api-key": key, "anthropic-version": "2023-06-01", "content-type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.read().decode("utf-8")
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"API {e.code}: {e.read().decode('utf-8', 'ignore')[:300]}")

def record_usage(what, model, usage, batch=False):
    row = {"at": iso(now()), "what": what, "model": model, "batch": batch,
           "input": usage.get("input_tokens", 0), "output": usage.get("output_tokens", 0),
           "cacheRead": usage.get("cache_read_input_tokens", 0),
           "cacheWrite": usage.get("cache_creation_input_tokens", 0)}
    with (DIR / "api-usage.jsonl").open("a") as f:
        f.write(json.dumps(row) + "\n")
    log(f"api {what}: {row['input']} in / {row['output']} out tokens ({model}{', batch' if batch else ''})")

def message_text(msg):
    return "".join(b.get("text", "") for b in msg.get("content", []) if b.get("type") == "text")

def parse_json(text):
    a, b = text.find("{"), text.rfind("}")
    if a < 0 or b <= a:
        raise RuntimeError("model returned no JSON")
    return json.loads(text[a:b + 1])

def api_json(prompt, model, max_tokens, what):
    msg = json.loads(api("/messages", {"model": model, "max_tokens": max_tokens,
                                       "messages": [{"role": "user", "content": prompt}]}))
    record_usage(what, model, msg.get("usage", {}))
    return parse_json(message_text(msg))

def voice_skill():
    """Wesley's talk-like-a-rat skill, if the desktop app has synced it to this Mac."""
    for p in sorted((Path.home() / ".claude/skills").glob("**/talk-like-a-rat/SKILL.md")):
        try:
            return p.read_text()[:14000]
        except Exception:
            pass
    return ""

def fetch_page(url, item_id, c):
    """Title, visible text and preview image of a public page. Plain HTTP, no browser."""
    out = {"title": "", "text": "", "image": None}
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0 (Macintosh) XMode-RatPoster"})
        raw = urllib.request.urlopen(req, timeout=25).read(800000).decode("utf-8", "ignore")
    except Exception as e:
        log(f"could not read {url}: {e}")
        return out
    m = re.search(r"<title[^>]*>(.*?)</title>", raw, re.S | re.I)
    out["title"] = html.unescape(m.group(1)).strip() if m else ""
    body = re.sub(r"(?is)<(script|style|noscript|svg)[^>]*>.*?</\1>", " ", raw)
    out["text"] = re.sub(r"\s+", " ", html.unescape(re.sub(r"(?s)<[^>]+>", " ", body))).strip()[:6000]
    m = re.search(r'<meta[^>]+property=["\']og:image["\'][^>]+content=["\']([^"\']+)', raw, re.I)
    if m:
        try:
            dest = Path(c["mediaFolder"]) / f"{item_id}.jpg"
            img = urllib.request.Request(html.unescape(m.group(1)), headers={"User-Agent": "Mozilla/5.0"})
            dest.write_bytes(urllib.request.urlopen(img, timeout=25).read(8000000))
            out["image"] = str(dest)
        except Exception as e:
            log(f"preview image not saved: {e}")
    return out

def write_params(item, c):
    """The Messages API request that writes every platform's text for one queue item."""
    platforms = item.get("platforms") or c["defaultPlatforms"]
    link, facts = None, ""
    if item["kind"] == "sales":
        prod = item.get("product") or ""
        link = (c.get("productURLs") or {}).get(prod)
        approved = (c.get("productFacts") or {}).get(prod)
        page = fetch_page(link, item["id"], c) if link else {"title": "", "text": ""}
        facts = f'Product "{prod}".' + (f" Public sales page: {link}" if link else " No sales page on file: add no link.")
        if approved:
            facts += f"\nApproved facts (the only source for price and contents):\n{approved}"
        if page["text"]:
            facts += f'\nSales page title: {page["title"]}\nSales page text:\n{page["text"]}'
        if not approved and not page["text"]:
            facts += "\nNo product facts are on file: use only Wesley's instructions as facts."
        task = "SALES POST. No coupon codes, no discounts, no scarcity unless the page text states it."
    elif item["kind"] == "share":
        link = item.get("link") or ""
        page = fetch_page(link, item["id"], c)
        facts = f'Link: {link}\nPage title: {page["title"]}\nPage text:\n{page["text"]}'
        task = "SHARE POST: say why this link is worth the reader's time."
    else:
        task = "FREE POST: Wesley's text is the source; keep his meaning, fit each platform."
    skill = voice_skill()
    system = WRITER_RULES + "\n\n" + VOICE.format(lessons=lessons_text())
    if skill:
        system += "\n\nWesley's own voice guide (follow it):\n" + skill
    user = (f"{task}\n{facts}\n\nWesley's instructions / text:\n\"\"\"{item.get('instructions', '')}\"\"\"\n"
            f"Link to include: {link or 'none'}\nPlatforms (the JSON keys to return): {json.dumps(platforms)}")
    return {"model": c.get("writeModel", "claude-sonnet-5-5"), "max_tokens": int(c.get("maxOutputTokens", 2500)),
            # the system block repeats in every request, so it is marked cacheable
            "system": [{"type": "text", "text": system, "cache_control": {"type": "ephemeral"}}],
            "messages": [{"role": "user", "content": user}]}

def check_texts(texts, platforms):
    """Keeps only usable texts; a Facebook text with a link in it is dropped (house rule)."""
    out, problems = {}, {}
    for p in platforms:
        t = texts.get(p)
        if not isinstance(t, str) or not t.strip():
            problems[p] = "no text written"; continue
        if p == "facebook" and re.search(r"https?://|www\.|\b[\w-]+\.(com|be|io|net|org|dev)\b", t, re.I):
            problems[p] = "Facebook text contained a link"; continue
        out[p] = t.strip()
    return out, problems

def get_texts(item, c):
    drafts = load("drafts.json", {})
    d = drafts.get(item["id"])
    if d and d.get("texts"):
        return d["texts"]
    params = write_params(item, c)
    msg = json.loads(api("/messages", params))
    record_usage(f"write {item['id']}", params["model"], msg.get("usage", {}))
    texts = parse_json(message_text(msg))
    drafts = load("drafts.json", {})
    drafts[item["id"]] = {"texts": texts, "at": iso(now()), "via": "direct"}
    save("drafts.json", drafts)
    return texts

def prewrite(c):
    """Batch API: posts scheduled for later are written ahead at half price."""
    if not c.get("useBatch", True) or not os.environ.get("ANTHROPIC_API_KEY"):
        return
    drafts, pending = load("drafts.json", {}), load("batches.json", {})
    for bid in list(pending):
        try:
            info = json.loads(api(f"/messages/batches/{bid}"))
            if info.get("processing_status") != "ended":
                continue
            for line in api(info["results_url"]).splitlines():
                r = json.loads(line)
                if r.get("result", {}).get("type") == "succeeded":
                    msg = r["result"]["message"]
                    record_usage(f"write {r['custom_id']}", msg.get("model", "?"), msg.get("usage", {}), batch=True)
                    try:
                        drafts.setdefault(r["custom_id"], {"texts": parse_json(message_text(msg)),
                                                           "at": iso(now()), "via": "batch"})
                    except Exception as e:
                        log(f"batch result for {r['custom_id']} unusable: {e}")
            del pending[bid]
        except Exception as e:
            log(f"batch {bid}: {e}")
    waiting = {i for ids in pending.values() for i in ids}
    todo = [i for i in load("queue.json", []) if i.get("status") == "queued" and i["id"] not in drafts
            and i["id"] not in waiting and parse(i["when"]) - now() > timedelta(minutes=30)]
    if todo:
        try:
            res = json.loads(api("/messages/batches", {"requests": [
                {"custom_id": i["id"], "params": write_params(i, c)} for i in todo]}))
            pending[res["id"]] = [i["id"] for i in todo]
            log(f"batch {res['id']}: writing {len(todo)} scheduled post(s) ahead")
        except Exception as e:
            log(f"batch submit failed: {e}")
    save("drafts.json", drafts); save("batches.json", pending)

def run_poster(job, c):
    """Runs the scripted poster (post.py) with the Playwright virtualenv."""
    py = DIR / "venv/bin/python"
    if not py.exists():
        return {"rows": [], "error": "posting scripts are not installed (see docs/POSTING-SCRIPTS.md)"}
    job_path = DIR / "post-job.json"
    job_path.write_text(json.dumps(job, ensure_ascii=False))
    result = DIR / "post-result.json"
    if result.exists():
        result.unlink()
    try:
        subprocess.run([str(py), str(Path(__file__).with_name("post.py")), str(job_path)],
                       capture_output=True, text=True, timeout=900)
    except subprocess.TimeoutExpired:
        return {"rows": [], "error": "posting script timed out"}
    return load("post-result.json", {"rows": [], "error": "posting script produced no result"})

# ---------- jobs ----------

def lock():
    f = open(DIR / ".lock", "w")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        log("another engine job is running; skipping")
        sys.exit(0)
    return f

def do_post(item_id, c):
    """Write with one API call, then post with scripts. No coupons, no AI in the browser."""
    q = load("queue.json", [])
    item = next((i for i in q if i["id"] == item_id), None)
    if not item:
        log(f"post {item_id}: not in queue"); return
    item["status"] = "posting"; save("queue.json", q)
    platforms = item.get("platforms") or c["defaultPlatforms"]
    rows, fatal = [], None
    try:
        texts, problems = check_texts(get_texts(item, c), platforms)
        rows = [{"platform": p, "text": None, "posted": False, "drafted": False, "url": None, "error": e}
                for p, e in problems.items()]
        images = item.get("images") or []
        auto = Path(c["mediaFolder"]) / f"{item['id']}.jpg"
        if not images and auto.exists():
            images = [str(auto)]
        if texts:
            res = run_poster({"id": item["id"], "dryRun": bool(c.get("dryRun", True)),
                              "cdp": f"http://127.0.0.1:{c['cdpPort']}", "platforms": list(texts),
                              "texts": texts, "images": images, "urls": c["platformURLs"],
                              "profiles": c["profileURLs"], "shots": c["mediaFolder"]}, c)
            fatal = res.get("error")
            rows += res.get("rows", [])
            if fatal and not res.get("rows"):
                rows += [{"platform": p, "text": t, "posted": False, "drafted": False, "url": None, "error": fatal}
                         for p, t in texts.items()]
    except Exception as e:
        fatal = str(e)[:300]
    q = load("queue.json", [])
    item = next((i for i in q if i["id"] == item_id), item)
    posted = load("posted.json", [])
    for r in rows:
        posted.append({
            "id": uuid.uuid4().hex[:10], "queueId": item["id"], "kind": item["kind"],
            "title": item.get("title") or item.get("link") or "post", "product": item.get("product"),
            "platform": r.get("platform"), "url": r.get("url"), "code": None, "text": r.get("text"),
            "posted": bool(r.get("posted")), "error": r.get("error"), "postedAt": iso(now()), "checkpoints": {}})
    save("posted.json", posted)
    ok = sum(1 for r in rows if r.get("posted"))
    drafted = sum(1 for r in rows if r.get("drafted"))
    item["status"] = "posted" if ok else ("drafted" if drafted else "failed")
    save("queue.json", q)
    log(f"post {item_id}: {ok} posted, {drafted} left as draft in the composer"
        + (f", error: {fatal}" if fatal else ""))

def track(c, force=False):
    posted = load("posted.json", [])
    due = []
    for row in posted:
        if not row.get("posted"):
            continue
        age = (now() - parse(row["postedAt"])).total_seconds() / 3600
        for h in CHECKPOINTS:
            if age >= h and (str(h) not in row["checkpoints"] or (force and h == max(x for x in CHECKPOINTS if age >= x))):
                due.append((row, h)); break
    if not due:
        log("track: nothing due"); return
    rows = [{"id": r["id"], "platform": r["platform"], "url": r["url"], "code": r.get("code"),
             "product": r.get("product"), "checkpoint": f"{h}h"} for r, h in due]
    prompt = f"""You track results of The XSS Rat's social posts. Read only, never post or edit anything.
For each row below:
- Open the post URL and read: views/impressions, likes, reposts/shares, replies/comments (null if hidden).
- If it has a coupon code: in Podia ({c['podiaAdminURL']}) open the coupon list and read how many times
  that code was used and the revenue it brought (null if not shown).
{BROWSER_RULES.format(maxa=c['maxBrowserActions'], profiles='n/a')}
Rows: {json.dumps(rows)}
End with exactly one line:
RESULT_JSON: {{"rows":[{{"id":"...","views":0,"likes":0,"reposts":0,"replies":0,"couponUses":0,"revenue":0.0}}]}}"""
    res = run_claude(prompt, c["trackModel"], c)
    if not res:
        return
    posted = load("posted.json", [])
    by = {r["id"]: r for r in posted}
    want = {r["id"]: h for r, h in due}
    for g in res.get("rows", []):
        r = by.get(g.get("id"))
        if not r:
            continue
        cp = {k: g.get(k) for k in ("views", "likes", "reposts", "replies", "couponUses", "revenue")}
        cp["at"] = iso(now())
        r["checkpoints"][str(want.get(r["id"], 1))] = cp
    save("posted.json", posted)
    log(f"track: updated {len(res.get('rows', []))} row(s)")

def lessons(c):
    posted = [p for p in load("posted.json", []) if p.get("checkpoints")]
    if len(posted) < 4:
        log("lessons: need at least 4 tracked posts"); return
    existing = load("lessons.json", [])
    data = [{k: p.get(k) for k in ("kind", "title", "platform", "postedAt", "text", "checkpoints")} for p in posted[-60:]]
    prompt = f"""Below are The XSS Rat's recent social posts with engagement and coupon sales at 1/4/24/72 hours.
Find patterns that are backed by the numbers (hook type, platform, time of day, length, product,
call to action). Ignore anything with fewer than 3 posts behind it. Do not repeat these existing lessons:
{json.dumps([l['text'] for l in existing])}
Data: {json.dumps(data, ensure_ascii=False)}
End with exactly one line:
RESULT_JSON: {{"lessons":[{{"text":"one actionable rule for future posts","evidence":"the numbers behind it"}}]}}"""
    try:
        res = api_json(prompt, c.get("lessonsModel", "claude-haiku-5-5"), 1500, "lessons")
    except Exception as e:
        log(f"lessons: {e}"); return
    if not res:
        return
    for l in res.get("lessons", []):
        existing.append({"id": uuid.uuid4().hex[:10], "text": l.get("text", ""), "evidence": l.get("evidence", ""),
                         "status": "suggested", "created": iso(now())})
    save("lessons.json", existing)
    save("lessons-state.json", {"last": iso(now())})
    log(f"lessons: {len(res.get('lessons', []))} new suggestion(s)")

def keys(c):
    prompt = f"""Wesley wants API keys/tokens for these services, created in his logged-in Chrome where the
service allows it without paying, without accepting new legal terms on his behalf and without
identity checks: {json.dumps(c['keyTargets'])}.
For each: open its developer/settings page, and if a key or token can be created by clicking,
create it with the name "X mode Rat Poster" and copy the value. If it needs payment, an app review,
a terms acceptance, 2FA or anything you are unsure of, do NOT do it: report what Wesley must do.
{BROWSER_RULES.format(maxa=c['maxBrowserActions'], profiles='n/a')}
Do not print key values anywhere except in RESULT_JSON.
End with exactly one line:
RESULT_JSON: {{"created":{{"SECRET_NAME":"value"}},"todo":["what Wesley must do himself"]}}"""
    res = run_claude(prompt, c["postModel"], c)
    if not res:
        return
    created = res.get("created") or {}
    if created:
        p = DIR / "secrets-inbox.json"
        p.write_text(json.dumps(created)); os.chmod(p, 0o600)
    save("keys-todo.json", res.get("todo", []))
    log(f"keys: {len(created)} created, {len(res.get('todo', []))} need you")

def chrome(c):
    Path(c["chromeProfileDir"]).mkdir(parents=True, exist_ok=True)
    subprocess.Popen([c["chromePath"], f"--remote-debugging-port={c['cdpPort']}",
                      f"--user-data-dir={c['chromeProfileDir']}", "--no-first-run"],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    log("started posting Chrome (log in to X, LinkedIn, Facebook, YouTube and Podia once in this window)")

def tick(c):
    prewrite(c)
    q = load("queue.json", [])
    for item in q:
        if item.get("status") == "queued" and parse(item["when"]) <= now():
            do_post(item["id"], c)
    track(c)
    st = load("lessons-state.json", {})
    if not st.get("last") or now() - parse(st["last"]) > timedelta(days=1):
        lessons(c)

def main():
    Path(DEFAULT_CONFIG["mediaFolder"]).mkdir(parents=True, exist_ok=True)
    c = config()
    cmd = sys.argv[1] if len(sys.argv) > 1 else "tick"
    if cmd == "chrome":
        chrome(c); return
    _l = lock()
    if cmd == "tick": tick(c)
    elif cmd == "post": do_post(sys.argv[2], c)
    elif cmd == "track": track(c, force="--force" in sys.argv)
    elif cmd == "lessons": lessons(c)
    elif cmd == "keys": keys(c)
    else: print(__doc__)

if __name__ == "__main__":
    main()
