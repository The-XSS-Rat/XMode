#!/usr/bin/env python3
"""Rat Poster: scripted posting. No AI model is involved here.

Connects to the posting Chrome over CDP (it must be running and logged in), opens each
platform's composer, types the text and either stops (dry run: you press Post yourself)
or presses Post. Selectors live in SEL below: when a platform changes its page, fix it there.

Usage: post.py <job.json>   ->  writes post-result.json next to the job file
Job: {"id","dryRun","cdp","platforms":[...],"texts":{platform:text},"images":[paths],
      "urls":{platform:composerURL},"profiles":{platform:profileURL},"shots":folder}
"""
import json, sys, time
from pathlib import Path
from playwright.sync_api import sync_playwright

# Several selectors per step are tried in order (English and Dutch page text).
SEL = {
    "x": {
        "editor": ['[data-testid="tweetTextarea_0"]'],
        "file": 'input[data-testid="fileInput"]',
        "post": ['[data-testid="tweetButton"]'],
    },
    "linkedin": {
        "open": ['button.share-box-feed-entry__trigger', 'button:has-text("Start a post")',
                 'button:has-text("Bericht starten")', '[role="button"]:has-text("Start a post")'],
        "editor": ['div.ql-editor[contenteditable="true"]', 'div[role="textbox"][contenteditable="true"]'],
        "post": ['button.share-actions__primary-action'],
    },
    "facebook": {
        "open": ['div[role="button"]:has-text("What\'s on your mind")', 'div[role="button"]:has-text("Waar denk je aan")',
                 'div[role="button"]:has-text("Create post")', 'div[role="button"]:has-text("Bericht maken")'],
        "editor": ['div[role="dialog"] div[contenteditable="true"][role="textbox"]'],
        "post": ['div[role="dialog"] div[aria-label="Post"][role="button"]',
                 'div[role="dialog"] div[aria-label="Plaatsen"][role="button"]'],
    },
    "youtube": {
        "editor": ['#contenteditable-root'],
        "post": ['#submit-button button', '#submit-button'],
    },
}
LOGIN_HINTS = ("/login", "/signin", "accounts.google.com", "/checkpoint", "/i/flow/login", "/uas/login")


def first(page, selectors, timeout=15000):
    """First selector that becomes visible; raises with the step's selectors if none does."""
    end = time.time() + timeout / 1000
    while time.time() < end:
        for s in selectors:
            loc = page.locator(s).first
            try:
                if loc.is_visible():
                    return loc
            except Exception:
                pass
        time.sleep(0.5)
    raise RuntimeError("page element not found: " + " | ".join(selectors))


def type_text(page, text):
    lines = text.replace("\r", "").split("\n")
    for i, line in enumerate(lines):
        if line:
            page.keyboard.insert_text(line)
        if i < len(lines) - 1:
            page.keyboard.press("Enter")
        time.sleep(0.05)


def post_one(ctx, platform, job):
    text = job["texts"][platform]
    sel = SEL[platform]
    row = {"platform": platform, "text": text, "posted": False, "drafted": False, "url": None, "error": None}
    page = ctx.new_page()
    try:
        page.goto(job["urls"][platform], wait_until="domcontentloaded", timeout=45000)
        time.sleep(4)
        if any(h in page.url for h in LOGIN_HINTS):
            raise RuntimeError("not logged in on this platform in the posting Chrome")
        if "open" in sel:
            first(page, sel["open"]).click()
            time.sleep(2)
        editor = first(page, sel["editor"])
        editor.click()
        time.sleep(1)
        type_text(page, text)
        time.sleep(2)
        notes = []
        if job.get("images"):
            if sel.get("file"):
                page.set_input_files(sel["file"], job["images"][:4])
                time.sleep(6)
            else:
                notes.append("image not attached (no script for images on this platform yet)")
        shot = Path(job["shots"]) / f'{job["id"]}-{platform}.png'
        try:
            page.screenshot(path=str(shot))
        except Exception:
            pass
        if job.get("dryRun", True):
            row["drafted"] = True
            row["error"] = "; ".join(["dry run: text is in the composer, press Post yourself"] + notes)
            return row            # tab stays open on purpose
        first(page, sel["post"]).click()
        time.sleep(6)
        row["posted"] = True
        row["url"] = job.get("profiles", {}).get(platform)
        if platform == "x":
            try:
                page.goto(job["profiles"]["x"], wait_until="domcontentloaded", timeout=30000)
                time.sleep(4)
                href = page.locator('article a[href*="/status/"]').first.get_attribute("href")
                if href:
                    row["url"] = "https://x.com" + href if href.startswith("/") else href
            except Exception:
                pass
        if notes:
            row["error"] = "; ".join(notes)
        page.close()
        return row
    except Exception as e:
        row["error"] = str(e)[:300]
        return row


def main():
    job_path = Path(sys.argv[1])
    job = json.loads(job_path.read_text())
    out = {"rows": [], "error": None}
    try:
        with sync_playwright() as p:
            try:
                browser = p.chromium.connect_over_cdp(job["cdp"], timeout=8000)
            except Exception:
                raise RuntimeError("posting Chrome is not running (Rat Poster > Config > Start posting Chrome)")
            ctx = browser.contexts[0]
            for platform in job["platforms"]:
                if platform not in job["texts"] or platform not in SEL:
                    out["rows"].append({"platform": platform, "text": job["texts"].get(platform), "posted": False,
                                        "drafted": False, "url": None, "error": "no text or no script for this platform"})
                    continue
                out["rows"].append(post_one(ctx, platform, job))
                time.sleep(5)
    except Exception as e:
        out["error"] = str(e)[:300]
    (job_path.parent / "post-result.json").write_text(json.dumps(out, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
