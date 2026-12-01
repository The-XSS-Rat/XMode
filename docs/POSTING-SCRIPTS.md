# Rat Poster: scripted posting

Code: `poster/post.py`. Posting uses no AI model. A Playwright script connects to the posting Chrome,
opens each platform's composer, types the text the API wrote, and either stops (dry run) or presses Post.

## Flow for one post

1. `engine.py` gets the texts (from `drafts.json`, or one API call).
2. It writes `post-job.json` and runs `post.py` with the Python in `poster/venv`.
3. `post.py` connects to Chrome on `127.0.0.1:9222`, the port in `cdpPort`.
4. Per platform: open the composer URL, check you are logged in, type the text, take a screenshot
   into the media folder as `<post id>-<platform>.png`.
5. Dry run: the tab stays open with the text in the composer. Otherwise: press Post, close the tab.
6. `post-result.json` goes back to the engine, which writes one row per platform into the Posted tab.

## Dry run

`dryRun` is `true` by default. Nothing is published by the script; you read each composer and press
Post. The queue item shows `drafted` and each Posted row says "dry run: text is in the composer".

Keep it on until every platform has landed its draft correctly at least once. The scripts were written
without a logged-in session to test against, so the first runs are the test.

## The posting Chrome

Config tab > **Start posting Chrome** opens Chrome with its own profile folder
(`poster/chrome-profile`) and remote control switched on. Log in there once per platform. It is
separate from your normal Chrome, so your everyday tabs and extensions are not touched.

It must be running when a post is due. If it is not, the post fails with
"posting Chrome is not running" and you can press Post now again later.

## Platform status

| Platform | Opens | Types text | Attaches image | Presses Post | Reads the post URL |
|---|---|---|---|---|---|
| X | `x.com/compose/post` | Yes | Yes (up to 4) | Yes | Yes, newest post on your profile |
| LinkedIn (personal) | Feed, "Start a post" | Yes | Not yet | Yes | No, profile URL is stored |
| Facebook page | Page, "What's on your mind" | Yes | Not yet | Yes | No, page URL is stored |
| YouTube community | Composer URL | Yes | Not yet | Yes | No, posts page URL is stored |

All four are untested against the live sites. LinkedIn company pages (The XSS Rat, RatCTF) and Discord
have no script; your scheduled Rat Lair tasks still cover those.

The YouTube composer URL is set to your channel's community composer (the one your Rat Lair tasks use).

## When a platform changes its page

A script that cannot find a button fails with `page element not found: <selectors>` and posts nothing
on that platform. To fix it:

1. Open the composer in the posting Chrome, right-click the element > Inspect.
2. Find a stable attribute (`data-testid`, `aria-label`, `id`).
3. Add it to that platform's list in `SEL` at the top of `poster/post.py`. Lists are tried in order.
   Dutch and English labels are both listed where the page text is used.
4. Run `./build.sh` so the app bundle gets the new script.

## Still done by Claude Code, not by scripts

| Job | Needs | State |
|---|---|---|
| Tracking views, likes, replies at 1/4/24/72 h | `claude` CLI and the Playwright MCP | Skipped while the CLI is not installed |
| "Let the bot create API keys where it can" | Same | Skipped |

Without tracking there are no numbers, so the daily lessons job has nothing to learn from yet.
Coupons are no longer created at all.

## Run it by hand

```sh
cd ~/Code/XMode/poster
python3 engine.py chrome          # start the posting Chrome
ANTHROPIC_API_KEY=... python3 engine.py post <queue id>
python3 engine.py tick            # due posts, batch writing, tracking, lessons
```

The previous engine is kept as `poster/engine.py.before-api`.
