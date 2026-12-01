# Task alerts — a sticky toast for every new task

X mode shows a toast in the top-right corner for every new task. It stays until you click **Got it**,
**Open** or **×**, also across restarts. Menu: **Task alerts** (on/off, feed status, test toast,
acknowledge all, feeds folder, set token).

Sources:

| Source | How it reaches X mode |
|---|---|
| requests.hackxpert.com | X mode polls `GET /api/feed` every 60 s with a Bearer token from the Keychain (service `com.thexssrat.xmode.requests-feed`). |
| Rat Board + the other two claude.ai artifacts | A Claude scheduled task (every 15 min) writes `~/Library/Application Support/XMode/task-feeds/artifacts.json`. |
| Anything else | Drop `{"source":"…","tasks":[{"id":"…","title":"…","detail":"…","url":"https://…"}]}` into `task-feeds/`. `once-*.json` files are removed after reading. |

The first time a feed shows up, its existing tasks are recorded silently (no flood of old ones). After that each new id toasts once.

## Install on a Mac (Pro and Air)

```bash
cd ~/Code/XMode && git pull --ff-only && ./build.sh && open "/Applications/X mode.app"
```

Feed token (login Keychain must be unlocked; run in Terminal, not from an agent):

```bash
cd ~/labs-control && git pull --ff-only && KUBECONFIG=~/.kube/toolsandinfra-admin.yaml tools/xmode_feed_token.sh
```

When X mode first reads the token, macOS asks to use the Keychain item: **Always Allow**.
Test: menu → Task alerts → **Send a test toast**.

## Scheduled task for the artifacts (create it in the Claude app on each Mac)

Schedule: every 15 minutes (`*/15 * * * *`). Title: `X mode artifact tasks`. Prompt:

```
Write the open tasks from three of my claude.ai artifacts into a file X mode reads. Read only; change nothing in the artifacts.

Artifacts:
- Rat Board: https://claude.ai/artifact/2vfnzAyxy1KjEmkQ16VS2p
- https://claude.ai/artifact/6oxWQQG8rSEjcfLHo8mMrQ
- https://claude.ai/artifact/6rqhB6ATpWxtbLYk3LW3LD

For each artifact, use the ArtifactData tool (list / query) on its task-like collections (on the Rat Board: tasks, oneoff,
weekly, workreq; on the others: whatever collections hold tasks, requests or to-dos). A task is open when it is not
marked done / decided / closed.

Write ~/Library/Application Support/XMode/task-feeds/artifacts.json (write a temp file in the same folder, then mv it over) as:
{"source":"Artifacts","tasks":[{"id":"<artifact short name>:<collection>:<doc id>","title":"<task text, max 120 chars>",
"source":"<artifact name>","detail":"<owner / priority if present>","url":"<the artifact URL>"}]}

Ids must be stable between runs. Leave out e-mail addresses, tokens and private notes. If an artifact cannot be read, keep
its tasks from the previous file instead of dropping them. Do not post to Discord. Reply with one line: how many open tasks per artifact.
```
