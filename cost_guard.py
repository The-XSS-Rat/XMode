#!/usr/bin/python3
"""X mode cost guard: a Claude Code hook (UserPromptSubmit + PreToolUse on Bash).

Runs locally on every prompt and shell command, costs no tokens to run, and only adds a
few lines to Claude's context when something looks needlessly expensive:
  - tokens   (huge pastes, bloated context, Opus on trivial work, agent fan-outs)
  - servers  (new/larger paid infrastructure while existing capacity is listed in the inventory)
  - build/test/deploy (full suites, no-cache builds, deploy-everything)
Commands that create or scale paid infrastructure are held for confirmation.
Inventory:  ~/Library/Application Support/XMode/cost-inventory.json
Log:        ~/Library/Application Support/XMode/cost-guard.log
It never blocks Claude Code on its own errors: any failure exits 0 silently.
"""
import json, os, re, subprocess, sys, time

DIR = os.path.expanduser("~/Library/Application Support/XMode")
INV, STATE, LOG = (os.path.join(DIR, n) for n in ("cost-inventory.json", "cost-guard-state.json", "cost-guard.log"))


def load(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except Exception:
        return default


def notify(title, body):
    if os.environ.get("XMODE_GUARD_QUIET"):
        return
    try:
        script = "display notification %s with title %s" % (
            json.dumps(body[:220], ensure_ascii=False), json.dumps(title, ensure_ascii=False))
        subprocess.run(["/usr/bin/osascript", "-e", script], timeout=3, capture_output=True)
    except Exception:
        pass


def money(inv, items):
    default = inv.get("currency", "EUR")
    totals, unknown = {}, 0
    for i in items:
        c = i.get("monthlyCost")
        if isinstance(c, (int, float)):
            cur = i.get("currency", default)
            totals[cur] = totals.get(cur, 0) + c
        else:
            unknown += 1
    parts = ["%s %.2f/month recorded" % (cur, v) for cur, v in sorted(totals.items())]
    if unknown:
        parts.append("%d with no price recorded yet" % unknown)
    return ", ".join(parts)


def infra_line(inv):
    servers = inv.get("servers", [])
    names = ", ".join("%s (%s)" % (s["name"], s.get("kind", "server")) for s in servers)
    return "Wesley already pays for %d servers/clusters: %s. Cost: %s." % (len(servers), names, money(inv, servers))


def session_usage(transcript):
    """Context size of the latest turn and the model in use, from the tail of the transcript."""
    ctx, model = 0, ""
    try:
        size = os.path.getsize(transcript)
        with open(transcript, "rb") as f:
            f.seek(max(0, size - 2_000_000))
            lines = f.read().decode("utf-8", "ignore").splitlines()
        for line in reversed(lines):
            try:
                msg = json.loads(line).get("message") or {}
            except Exception:
                continue
            u = msg.get("usage")
            if u:
                ctx = sum(int(u.get(k) or 0) for k in ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"))
                model = msg.get("model", "")
                break
    except Exception:
        pass
    return ctx, model


INFRA_PROMPT = re.compile(
    r"\b(new|another|extra|additional|second|separate|dedicated|spin\s?up|provision|create|add|set\s?up|buy|order|rent)\b.{0,50}"
    r"\b(server|vps|vm|cluster|node\s?pool|nodes?|droplet|linode|instance|database|db server|volume|load\s?balancer|gpu|runner|agent machine)\b"
    r"|\b(scale\s?up|resize|upgrade|bigger|more (ram|cpu|nodes|replicas))\b.{0,40}\b(cluster|nodes?|plan|pool|server|vps|replicas|instance)\b", re.I | re.S)
WASTE_PROMPT = [
    ("full-suite", re.compile(r"\b(run|rerun|execute)\b.{0,25}\b(all|every|the (full|whole|entire|complete))\b.{0,25}\b(tests?|suite|e2e|playwright|specs?)\b", re.I),
     "Full test run requested. Run only the specs touched by the change first; run the full suite once, at the end."),
    ("rebuild-all", re.compile(r"\b(rebuild|redeploy|build|deploy)\b.{0,30}\b(everything|all (the )?(repos|sites|apps|images|services|clusters)|from scratch|without cache|no.cache)\b", re.I),
     "Rebuild/redeploy-everything requested. Limit it to the service that changed and keep the build cache."),
    ("ci-heavy", re.compile(r"\b(on every (push|commit)|nightly|every (hour|15 min|5 min)|matrix|all browsers|chromium,? firefox,? (and )?webkit)\b", re.I),
     "This adds recurring CI load. Prefer path filters, one browser on PRs, and the full matrix only on main or on a schedule."),
]
TOKEN_PROMPT = [
    ("fan-out", re.compile(r"\b(sub-?agents?|parallel agents?|agents? in parallel|agent team|deep research|ultrathink|fan.?out)\b", re.I),
     "Agent fan-out or extended thinking multiplies token use several times over. Use it only if one pass cannot do the job."),
    ("read-all", re.compile(r"\b(read|scan|review|audit|analy[sz]e|go through)\b.{0,25}\b(the )?(whole|entire|full|complete|every|all)\b.{0,25}\b(repo|repository|codebase|code base|project|files?|repos)\b", re.I),
     "Whole-codebase read requested. Name the folders or files that matter, or search first, so the full tree is not loaded into context."),
]
TRIVIAL = re.compile(r"\b(typo|rename|reformat|format|lint|commit|push|bump|change the (text|title|label|colou?r)|small (fix|change|tweak)|one.?liner|add a comment)\b", re.I)

SPEND_CMD = re.compile(
    r"linode-cli\s+(linodes|lke|volumes|nodebalancers|databases)\s+\S*(create|resize|clone|update|upgrade)"
    r"|\bterraform\s+apply\b|\bpulumi\s+up\b"
    r"|\b(doctl|hcloud|scw|aws|gcloud|az)\b.*\b(create|run-instances|resize)\b"
    r"|\bkubectl\s+scale\b|\bkubectl\s+autoscale\b"
    r"|\bhelm\s+(install|upgrade\s+--install)\b"
    r"|\bgh\s+codespace\s+create\b", re.I)
WASTE_CMD = [
    ("no-cache", re.compile(r"docker\s+(buildx\s+)?build\b.*--no-cache|docker\s+compose\s+build\b.*--no-cache", re.I),
     "Docker build without cache: rebuilds every layer on an 8 GB Mac. Drop --no-cache unless the cache is the bug."),
    ("pw-full", re.compile(r"playwright\s+test\s*($|[;&|]|--(?!grep|project|last-failed|only-changed))", re.I),
     "Playwright run with no file, --grep, --project or --last-failed filter: that is the whole suite."),
    ("gh-run", re.compile(r"\bgh\s+workflow\s+run\b", re.I),
     "Manual GitHub Actions run: uses Actions minutes. Check that a run for this commit is not already queued."),
]


def main():
    inv = load(INV, {})
    if not inv.get("enabled", True):
        return
    data = json.load(sys.stdin)
    event = data.get("hook_event_name", "")
    sid = data.get("session_id", "none")
    state = load(STATE, {})
    now = time.time()
    state = {k: v for k, v in state.items() if now - v < 86400}

    def fresh(key, minutes=30):
        k = "%s|%s" % (sid, key)
        if now - state.get(k, 0) < minutes * 60:
            return False
        state[k] = now
        return True

    flags, ask = [], None
    if event == "UserPromptSubmit":
        prompt = data.get("prompt", "")
        cc = inv.get("claudeCode", {})
        if INFRA_PROMPT.search(prompt) and fresh("infra"):
            flags.append("SERVERS: " + infra_line(inv) + " Check whether one of these has room before adding or enlarging anything.")
        for key, rx, msg in WASTE_PROMPT:
            if rx.search(prompt) and fresh(key):
                flags.append("BUILD/TEST/DEPLOY: " + msg)
        for key, rx, msg in TOKEN_PROMPT:
            if rx.search(prompt) and fresh(key):
                flags.append("TOKENS: " + msg)
        if len(prompt) > cc.get("pasteWarnChars", 6000) and fresh("paste", 10):
            flags.append("TOKENS: this prompt is about %d tokens of pasted text, and it is resent on every later turn. Save it to a file and point to the path instead." % (len(prompt) // 4))
        ctx, model = session_usage(data.get("transcript_path", ""))
        if ctx > cc.get("contextWarnTokens", 150000) and fresh("context", 60):
            flags.append("TOKENS: this session now carries about %dk tokens of context on every turn. /compact, or /clear if the next task is unrelated." % (ctx // 1000))
        if "opus" in model and len(prompt) < 240 and TRIVIAL.search(prompt) and fresh("model", 120):
            flags.append("TOKENS: small mechanical task on Opus (his default is Opus at high effort). /model sonnet or haiku does this for a fraction of the usage.")
    elif event == "PreToolUse" and data.get("tool_name") == "Bash":
        cmd = (data.get("tool_input") or {}).get("command", "")
        if SPEND_CMD.search(cmd):
            ask = "X mode cost guard: this command creates or scales paid infrastructure. " + infra_line(inv)
        for key, rx, msg in WASTE_CMD:
            if rx.search(cmd) and fresh(key):
                flags.append("BUILD/TEST/DEPLOY: " + msg)
    if not flags and not ask:
        return

    with open(STATE, "w") as f:
        json.dump(state, f)
    with open(LOG, "a") as f:
        for line in flags + ([ask] if ask else []):
            f.write("%s\t%s\t%s\t%s\n" % (time.strftime("%Y-%m-%d %H:%M"), event, os.path.basename(data.get("cwd", "")), line))
    notify("X mode cost guard", (ask or flags[0]).split(": ", 1)[-1])

    out = {"hookEventName": event}
    if flags:
        out["additionalContext"] = (
            "X mode cost guard (Wesley's automatic local check):\n- " + "\n- ".join(flags) +
            "\nTell Wesley the cheaper option in one or two lines before you start. "
            "Never create or scale paid infrastructure without his explicit go-ahead in this conversation.")
    if ask:
        out["permissionDecision"] = "ask"
        out["permissionDecisionReason"] = ask
    print(json.dumps({"hookSpecificOutput": out}))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
    sys.exit(0)
