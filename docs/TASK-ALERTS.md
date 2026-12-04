# Task alerts — a sticky toast for every new task

X mode shows a toast in the top-right corner for every new task. It stays until you click **Got it**,
**Open** or **×**, also across restarts. Menu: **Task alerts** (on/off, feed status, test toast,
acknowledge all, feeds folder, set token).

Sources:

| Source | How it reaches X mode |
|---|---|
| requests.hackxpert.com | X mode polls `GET /api/feed` every 60 s with a Bearer token from the Keychain (service `com.thexssrat.xmode.requests-feed`). |
| Rat Board + Rat Hunt artifacts | A Claude scheduled task (hourly; Claude scheduled tasks run at most once an hour) writes `~/Library/Application Support/XMode/task-feeds/artifacts.json`. |
| Anything else | Drop `{"source":"…","tasks":[{"id":"…","title":"…","detail":"…","url":"https://…"}]}` into `task-feeds/`. `once-*.json` files are removed after reading. |

## Workspace tab watcher (Alignerr / taiga.ant.dev)

Menu: **Workspace tab watcher**. A workspace tab shows a tree icon with a blue dot while a run is going and a green
check when it is done. X mode reads a copy of Chrome's own icon store (`Favicons` in each Chrome profile) every 20 s.
A page that had the blue dot and now has the green check gets one sticky toast ("Finished: <tab title>") and a line
in the menu (last 8). No Automation permission and no JavaScript in the page are needed; nothing leaves the Mac.

- Pages that were already finished when X mode first saw them do not toast.
- Chrome writes the icon store a few seconds after the icon changes, so the toast can be a little late.
- Incognito windows are not seen (Chrome stores no icons for them).
- Settings: `~/Library/Application Support/XMode/tabwatch.json` (`enabled`, `checkSeconds`, `urlContains`).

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

Schedule: every hour (`0 * * * *`), the shortest interval Claude scheduled tasks allow. Title: `X mode artifact tasks`. Prompt:

```
Write the open tasks from my Rat Board and Rat Hunt artifacts into a file X mode reads. Read only: change nothing in the artifacts. No Discord posts.

Use the ArtifactData tool (action "list", query.limit 1000, out_dir in your scratchpad so rows don't fill the context):
- Rat Board https://claude.ai/artifact/2vfnzAyxy1KjEmkQ16VS2p, collections "tasks", "oneoff", "weekly", "workreq".
  Open = done is not true. Title = text. Detail = "<owner> · P<prio> · <collection>".
- Rat Hunt https://claude.ai/artifact/6rqhB6ATpWxtbLYk3LW3LD, collection "tasks".
  Open = done is not true and hidden is not true. Title = title. Detail = "<urgency> · <source>".

With a short python3 script, write ~/Library/Application Support/XMode/task-feeds/artifacts.json (write .artifacts.tmp in the same folder, then os.replace) as
{"source":"Artifacts","tasks":[{"id":"ratboard:<collection>:<doc id>" or "rathunt:tasks:<doc id>","title":"<max 120 chars, e-mail addresses replaced by [email]>","source":"Rat Board" or "Rat Hunt","detail":"…","url":"<that artifact's URL>"}]}

If one artifact can't be read, keep its tasks from the existing file instead of dropping them. Delete your scratchpad copies afterwards. Reply with one line: open tasks per artifact.
```

The Inbox at a glance artifact (6oxWQQG8rSEjcfLHo8mMrQ) is left out: it is a dashboard of mail snapshots with no task list. Its
action-needed notices come from the requests app, which already feeds X mode.

On the Pro the first snapshot was written by hand on 1 Dec 2026 (75 open tasks, recorded silently), so the scheduled task's
first run toasts only tasks added since.
