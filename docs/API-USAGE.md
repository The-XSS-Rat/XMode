# Rat Poster: how it uses the Anthropic API

Code: `poster/engine.py`, section "Anthropic API". Everything runs over plain HTTPS from Python's
standard library. No SDK, no Claude Code, no browser.

## The calls

| Job | When | Endpoint | Model (config key) | Default |
|---|---|---|---|---|
| Write a post now | "Post now", or a queued post is due and has no draft | `POST /v1/messages` | `writeModel` | `claude-sonnet-5-5` |
| Write scheduled posts ahead | Every tick (5 min), for posts due more than 30 min from now | `POST /v1/messages/batches` | `writeModel` | `claude-sonnet-5-5` |
| Collect batch results | Every tick while a batch is open | `GET /v1/messages/batches/{id}`, then its `results_url` | | |
| Daily lessons | Once a day, after 4 or more tracked posts exist | `POST /v1/messages` | `lessonsModel` | `claude-haiku-5-5` |

One write call produces the text for every platform of one post, as a single JSON object:
`{"x": "...", "linkedin": "...", "facebook": "...", "youtube": "..."}`.

## What is sent

```json
{
  "model": "claude-sonnet-5-5",
  "max_tokens": 2500,
  "system": [{
    "type": "text",
    "text": "<writer rules> + <voice and platform rules> + <accepted lessons> + <talk-like-a-rat skill text>",
    "cache_control": {"type": "ephemeral"}
  }],
  "messages": [{
    "role": "user",
    "content": "<SALES | SHARE | FREE task> + <product facts or link text> + <your instructions> + <link> + <platform keys>"
  }]
}
```

- **Voice:** the engine looks for your `talk-like-a-rat` skill under `~/.claude/skills/` and puts its
  text in the system block. If it is missing, a short built-in description of your voice is used.
- **Product facts:** `productFacts` in `config.json`. For 950 these are the selling points you approved
  on 27 Nov 2026. The Podia sales page cannot be read by a plain request (it answers with a browser
  check), so the page text is only added when a fetch succeeds.
- **Share posts:** the linked page's title and text, when the site allows a plain request.
- **Not sent:** your key (it is a header), your Chrome session, passwords, anything from other X mode
  features.

## Cheap features in use

| Feature | What it does here | Saving |
|---|---|---|
| Sonnet instead of Opus | Writing | Half the price per token, see below |
| Haiku for lessons | Pattern-finding over your post results | Far cheaper again |
| Batch API | Scheduled posts are written ahead, asynchronously | 50% off every token in the batch |
| Prompt caching | The system block is marked cacheable | Repeated reads are billed at a small fraction of the input price |
| No model in the browser | Posting is done by scripts | Removes most of the old token use |
| Draft cache | A written post is stored in `drafts.json` and reused on retry | No second charge for the same post |

Prompt caching only pays off when two requests with the same system block arrive within the cache
lifetime (minutes), and only above a minimum prompt length. With a few posts a day, expect little
from it. The batch discount is the one that matters at your volume.

If a batch is not finished when its post is due, the post is written with a normal call so it is
never late. That post is then paid twice, once at half price.

## Prices (Claude pricing page, checked 30 Nov 2026)

| Model | Input per million tokens | Output per million tokens |
|---|---|---|
| Claude Haiku 5.5 | $0.10 (prompts up to 100k tokens) | $0.50 |
| Claude Sonnet 5.5 | $2 | $10 |
| Claude Opus 5.5 | $4 | $20 |

Source: https://platform.claude.com/docs/en/about-claude/pricing

## What a post costs (estimate)

Measured request size for a 950 sales post: about 4,000 input tokens (most of it the voice skill).
Output for four platforms: about 1,500 tokens (assumed, not measured).

| How | Calculation | Per post |
|---|---|---|
| Sonnet, direct | 4,000 x $2/M + 1,500 x $10/M | about $0.023 |
| Sonnet, batch | half of the above | about $0.012 |
| Opus, direct | 4,000 x $4/M + 1,500 x $20/M | about $0.046 |

Two posts a day on Sonnet is roughly $0.70 to $1.40 a month.

## See what you actually spent

- Logs tab: every call logs `api write <id>: N in / M out tokens (model, batch)`.
- `~/Library/Application Support/XMode/poster/api-usage.jsonl`: one line per call with `at`, `what`,
  `model`, `batch`, `input`, `output`, `cacheRead`, `cacheWrite`.
- The Claude Console shows the billed amount.

## Config keys (`~/Library/Application Support/XMode/poster/config.json`)

| Key | Default | Meaning |
|---|---|---|
| `writeModel` | `claude-sonnet-5-5` | Model that writes posts |
| `lessonsModel` | `claude-haiku-5-5` | Model for the daily lessons |
| `maxOutputTokens` | `2500` | Ceiling on one write reply |
| `useBatch` | `true` | Write scheduled posts ahead through the Batch API |
| `dryRun` | `true` | Fill the composers and stop; you press Post |
| `productFacts` | 950 filled in | Approved facts per product number; the only source for price and contents |
| `productURLs` | 950 filled in | Public link per product number, put in every post except Facebook |
| `popularProducts` | `["950"]` | The product picker in the Sales tab |

`useBatch` and `dryRun` also have switches in the Config tab.

## When something fails

| Log line | Cause | Fix |
|---|---|---|
| `ANTHROPIC_API_KEY is not set` | No key in the Keychain | API-SETUP.md, step 2 |
| `API 401` | Wrong or revoked key | New key, save it again |
| `API 404` with a model name | Model renamed or retired | Change `writeModel` / `lessonsModel` |
| `API 429` or `API 529` | Rate limit or overload | The post stays "failed"; press Post now again later |
| `model returned no JSON` | The reply was not a JSON object | Press Post now again; if it repeats, raise `maxOutputTokens` |
| `Facebook text contained a link` | The model put a URL in the Facebook text | That platform is skipped for this post, by design |

## Files

| File | Content |
|---|---|
| `drafts.json` | Written texts per queue item (`via`: direct or batch) |
| `batches.json` | Open batches and the queue items they cover |
| `api-usage.jsonl` | Token log |
| `engine.log` | Everything the engine did |

## Tested and not tested (30 Nov 2026)

Tested with a stand-in for the API: request building, the no-key error, JSON parsing, the Facebook
link rule, batch submit, batch collection, reuse of a batch draft at posting time, the usage log.

Not tested: a real API call. No key was available. The batch endpoints and reply fields are written
from the API documentation as I know it, so check the first real batch in the Logs tab.
