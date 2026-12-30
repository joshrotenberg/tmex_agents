#!/usr/bin/env python3
"""A stand-in for the Claude Code TUI, for driver tests.

Draws a Claude-like screen (composer box, busy footer), writes a session
file under $CLAUDE_CONFIG_DIR/projects/<slug>/<id>.jsonl, and runs the hook
commands from --settings exactly as Claude Code would (payload on stdin).

Prompts steer it:
  sleep N ...   busy for N seconds, then answer
  permission    raise a PermissionRequest hook for Write and answer with its decision
  permission hold   wait for .fake-claude-finish-permission before finishing the turn
  fail          StopFailure hook plus an API-error record
  die           exit 3 mid-turn
  nohook ...    answer with the end record only, no Stop hook
  nohook with trailing metadata   append metadata that crosses a transcript read boundary
  silent        swallow the prompt: no record, no hook
  dialog        leave a numbered dialog on screen after answering
  anything else answer "echo: <prompt>"
Escape interrupts a busy turn (interrupt record, no hook). Ctrl-C twice exits.
"""
import json, os, re, select, subprocess, sys, termios, time, tty, uuid

VERSION = "2.1.352"
args = sys.argv[1:]
prompt = None
if "--" in args:
    i = args.index("--")
    prompt = " ".join(args[i + 1:])
    args = args[:i]

def opt(name):
    for j, a in enumerate(args):
        if a == name and j + 1 < len(args):
            return args[j + 1]
        if a.startswith(name + "="):
            return a.split("=", 1)[1]
    return None

resume_id = opt("--resume")
if resume_id:
    session_id = os.environ.get("TMEX_FAKE_RESUME_SESSION_ID", resume_id)
else:
    session_id = opt("--session-id") or str(uuid.uuid4())
settings = json.load(open(opt("--settings"))) if opt("--settings") else {}
cfg = os.environ.get("CLAUDE_CONFIG_DIR", os.path.expanduser("~/.fake-claude"))
cwd = os.path.realpath(os.getcwd())
slug = re.sub(r"[^A-Za-z0-9]", "-", cwd)
session_file = os.path.join(cfg, "projects", slug, session_id + ".jsonl")
if resume_id:
    session_file = os.environ.get("TMEX_FAKE_RESUME_TRANSCRIPT", session_file)
os.makedirs(os.path.dirname(session_file), exist_ok=True)

out = sys.stdout
transcript = ["Fake Claude Code v" + VERSION, cwd, ""]
draft = ""
busy = None          # dict: until, prompt, kind
dialog = False
last_ctrl_c = 0.0
parent = None

# Continue the existing transcript's record chain on an explicit resume.
if resume_id:
    with open(session_file, encoding="utf-8") as history:
        for line in history:
            parent = json.loads(line)["uuid"]

def record(obj):
    global parent
    obj.setdefault("uuid", str(uuid.uuid4()))
    obj["parentUuid"] = parent
    obj["sessionId"] = session_id
    obj["version"] = VERSION
    parent = obj["uuid"]
    with open(session_file, "a") as f:
        f.write(json.dumps(obj) + "\n")

def hook(event, payload, capture=False):
    payload = dict(payload, session_id=session_id, transcript_path=session_file,
                   cwd=cwd, hook_event_name=event)
    outs = []
    for group in settings.get("hooks", {}).get(event, []):
        for h in group.get("hooks", []):
            r = subprocess.run(h["command"], shell=True, input=json.dumps(payload).encode(),
                               stdout=subprocess.PIPE, timeout=h.get("timeout", 60))
            outs.append(r.stdout.decode())
    return outs

def draw():
    rows, cols = os.get_terminal_size()
    rule = "─" * cols
    box = ["❯ " + (draft.split("\n")[0] if draft else "")]
    box += ["  " + l for l in draft.split("\n")[1:]]
    status = []
    if busy:
        status = ["✻ Pondering… (esc to interrupt)", ""]
    footer = "  ⏵⏵ don't ask on (shift+tab to cycle)" + (" · esc to interrupt" if busy else "")
    tail = status + [rule] + box + [rule, footer]
    if dialog:
        tail = [rule, " Do you want to proceed?", " ❯ 1. Yes", "   2. No", "", " Esc to cancel"]
    body = transcript[-(rows - len(tail)):]
    screen = body + [""] * (rows - len(tail) - len(body)) + tail
    out.write("\x1b[H\x1b[2J" + "\r\n".join(l[:cols] for l in screen[:rows]))
    out.flush()

def submit(text):
    global busy, dialog
    if text.startswith("/"):
        if text.strip() == "/exit":
            raise SystemExit(0)
        busy = {"until": time.time() + 1.0, "prompt": text, "kind": "command"}
        return
    if text.strip() == "silent":
        transcript.append("❯ " + text)
        return
    hook("UserPromptSubmit", {"prompt": text})
    record({"type": "user", "message": {"role": "user", "content": text}})
    transcript.append("❯ " + text)
    kind = text.split()[0] if text.split() else ""
    delay = 0.3
    if kind == "sleep":
        delay = float(text.split()[1])
    busy = {"until": time.time() + delay, "prompt": text, "kind": kind}

def finish():
    global busy, dialog
    b, busy = busy, None
    text, kind = b["prompt"], b["kind"]
    if kind == "command":
        if text.strip() == "/compact":
            hook("SessionStart", {"source": "compact"})
        transcript.append("⎿ " + text + " done")
        return
    if kind == "die":
        raise SystemExit(3)
    if kind == "fail":
        msg = "API Error: fake failure"
        record({"type": "assistant", "isApiErrorMessage": True, "message": {"id": str(uuid.uuid4()), "model": "<synthetic>", "role": "assistant", "content": [{"type": "text", "text": msg}], "stop_reason": "stop_sequence"}})
        hook("StopFailure", {"error": "server_error", "last_assistant_message": msg})
        transcript.append("⏺ " + msg)
        return
    answer = "echo: " + text
    if kind == "permission":
        outs = hook("PermissionRequest", {"tool_name": "Write", "tool_input": {"file_path": "hello.txt", "content": "hi"}})
        decision = "none"
        for o in outs:
            try:
                decision = json.loads(o)["hookSpecificOutput"]["decision"]["behavior"]
            except Exception:
                pass
        answer = "permission: " + decision
        if text == "permission hold":
            deadline = time.monotonic() + 10
            while not os.path.exists(".fake-claude-finish-permission"):
                if time.monotonic() >= deadline:
                    raise TimeoutError("test did not release the permission turn")
                time.sleep(0.02)
    if kind == "dialog":
        # Draw the dialog before the turn ends, so the next send sees it
        # however slowly the host runs.
        dialog = True
        transcript.append("⏺ " + answer)
        draw()
        transcript.pop()
    mid = "msg_" + uuid.uuid4().hex[:12]
    record({"type": "assistant", "message": {"id": mid, "model": "fake", "role": "assistant", "content": [{"type": "text", "text": answer}], "stop_reason": "end_turn", "usage": {"output_tokens": 3}}})
    if text == "nohook with trailing metadata":
        # The follower reads at most 1 MiB per poll, so it sees growth after the end record.
        record({"type": "file-history-snapshot", "padding": "x" * (1024 * 1024)})
    transcript.append("⏺ " + answer)
    if kind != "nohook":
        hook("Stop", {"last_assistant_message": answer})

def interrupt():
    global busy
    if busy and busy["kind"] != "command":
        record({"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": "[Request interrupted by user]"}]}})
        transcript.append("⎿ Interrupted")
    busy = None

def main():
    global draft, last_ctrl_c, dialog
    fd = sys.stdin.fileno()
    old = termios.tcgetattr(fd)
    tty.setraw(fd)
    out.write("\x1b[?1049h\x1b[?2004h")
    try:
        hook("SessionStart", {"source": "resume" if resume_id else "startup", "model": opt("--model") or "fake"})
        resume_release = os.environ.get("TMEX_FAKE_RESUME_RELEASE")
        if resume_id and resume_release:
            out.write("Waiting to draw the composer")
            out.flush()
            deadline = time.monotonic() + 15
            while not os.path.exists(resume_release):
                if time.monotonic() >= deadline:
                    raise TimeoutError("test did not release the composer")
                time.sleep(0.02)
        draw()
        if prompt:
            submit(prompt)
        buf = b""
        while True:
            if busy and time.time() >= busy["until"]:
                finish()
                draw()
            r, _, _ = select.select([fd], [], [], 0.05)
            if not r:
                continue
            buf += os.read(fd, 65536)
            while buf:
                if buf.startswith(b"\x1b[200~"):
                    end = buf.find(b"\x1b[201~")
                    if end < 0:
                        break
                    draft += buf[6:end].decode()
                    buf = buf[end + 6:]
                elif buf.startswith(b"\x1b"):
                    if len(buf) == 1:
                        r2, _, _ = select.select([fd], [], [], 0.05)
                        if r2:
                            buf += os.read(fd, 65536)
                            continue
                        buf = b""
                        if dialog:
                            dialog = False
                        else:
                            interrupt()
                    else:
                        m = re.match(rb"\x1b\[[0-9;]*[A-Za-z~]", buf)
                        buf = buf[m.end():] if m else buf[1:]
                elif buf[:1] in (b"\r", b"\n"):
                    buf = buf[1:]
                    if dialog:
                        dialog = False
                    elif draft and not busy:
                        text, draft = draft, ""
                        submit(text)
                elif buf[:1] == b"\x03":
                    buf = buf[1:]
                    now = time.time()
                    if now - last_ctrl_c < 2:
                        raise SystemExit(0)
                    last_ctrl_c = now
                    interrupt()
                else:
                    ch = buf[:1]
                    buf = buf[1:]
                    if ch >= b" ":
                        draft += ch.decode(errors="replace")
            draw()
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, old)
        out.write("\x1b[?2004l\x1b[?1049l")
        out.flush()

if __name__ == "__main__":
    main()
