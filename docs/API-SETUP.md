# Rat Poster: API setup

The Rat Poster writes its posts with the Anthropic API. This file covers the one-time setup.
What the API is used for, and what it costs, is in [API-USAGE.md](API-USAGE.md).
How posting works is in [POSTING-SCRIPTS.md](POSTING-SCRIPTS.md).

## What you need

| Item | Needed for | Status on 30 Nov 2026 |
|---|---|---|
| Anthropic API key | Writing posts, daily lessons | Not added yet |
| Posting Chrome, logged in | Posting | Not started yet |
| Playwright (Python) | Posting scripts | Installed in `~/Library/Application Support/XMode/poster/venv` |
| Claude Code CLI (`claude`) | Tracking engagement, "create API keys" only | Not installed; those two jobs are skipped |

## 1. Create the key

1. Sign in to the Claude Console at https://platform.claude.com with the account that should be billed.
2. Add a payment method or credits. API usage is billed per token on its own bill. It does not come out of
   the Max plan's usage limits.
3. Create an API key and name it `x-mode-rat-poster`. Copy it; it is shown once.
4. Set a monthly spend limit in the Console while you are there. The poster needs cents per day
   (see API-USAGE.md), so a low limit is enough and caps any mistake.

## 2. Give the key to X mode

1. Menu bar > X mode > Rat Poster > **Config** tab > **Secrets (macOS Keychain)**.
2. NAME: `ANTHROPIC_API_KEY` (exactly this). Value: the key. Click **Save to Keychain**.
3. The row should now read `ANTHROPIC_API_KEY  saved`.

The key lives in the macOS Keychain. X mode hands it to the engine as an environment variable for the
duration of one job. It is never written to `config.json`, the log or any other file.

## 3. Check the key works

Run this in Terminal (it costs a fraction of a cent):

```sh
curl -s https://api.anthropic.com/v1/messages \
  -H "x-api-key: $(security find-generic-password -s com.thexssrat.xmode.poster -a ANTHROPIC_API_KEY -w 2>/dev/null || echo PASTE_KEY_HERE)" \
  -H "anthropic-version: 2023-06-01" -H "content-type: application/json" \
  -d '{"model":"claude-haiku-5-5","max_tokens":20,"messages":[{"role":"user","content":"Say ok"}]}'
```

If the Keychain lookup prints nothing, replace the `$(...)` part with the key itself for this one test.
A JSON reply with `"type":"message"` means the key works. `authentication_error` means the key is wrong;
`not_found_error` on the model means the model name changed (see `writeModel` in API-USAGE.md).

## 4. First post

1. Config tab > **Start posting Chrome**. A separate Chrome window opens. Sign in there once to X,
   LinkedIn, Facebook and YouTube. Leave that window open whenever the poster should work.
2. Free post tab: write two lines, tick **Post now**, add it.
3. Dry run is on by default: the text is typed into each platform's composer and left there.
   Read it, then press Post yourself.
4. The Logs tab shows what happened, including the tokens used.

Turn dry run off (Config > Posting) only after the drafts have landed correctly on every platform.
