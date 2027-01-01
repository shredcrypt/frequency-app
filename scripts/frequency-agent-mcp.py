#!/usr/bin/env python3
"""MCP server so an AI tool can ask Frequency to read a page without bringing the window forward."""
import json
import os
import subprocess
import sys
import threading

AGENT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "frequency-agent.sh")

TOOLS = [
    {
        "name": "frequency_accounts",
        "description": "List Fansly and Instagram accounts in Frequency, plus open tabs (profile2, profile3 and profile4 flags say which isolated account a tab uses). Does not switch tabs, bring Frequency forward, or open Frequency if it is closed.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "frequency_read",
        "description": "Read a signed-in page in an invisible window. The tab the person is using is left alone, and Frequency is not brought forward. site is web (any https page, with the sign-ins of normal Frequency tabs, e.g. Product Hunt, Reddit, GitHub), profile2, profile3 or profile4 (Frequency's separate profiles, each with its own sign-ins; any https page), fansly, or instagram. In profile3 and profile4, if a login page, captcha or code check appears, a window opens for the person and this call waits up to wait seconds for Done, then returns handedOff and userNote. userPictures, when present, lists full paths of screenshots the person pasted into the note: open and look at every one before going on. account (fansly/instagram only) is the sidebar number (1, 2) or the account name. url must be https; for fansly/instagram it must be on that site. steps are visible button or tab labels to press with a real mouse click, in order, such as Statistics, Content, Timeline, 7 days. script is an optional JavaScript expression whose value is returned instead of the page text (it runs before the picture, so it can scroll). shot true also saves a 1100 px wide JPEG of the page and returns its path in shot. clicks are real mouse clicks too, for when a label is not enough, done after steps and before script: each is a CSS selector, or 'selector|exact text' such as '[role=dialog] button|Reply'. waitText waits (up to max(hold,15) s) until the page text contains it and returns waitTextSeen; hold keeps the page open that many seconds (max 30) after the clicks so a send can finish. A clicks entry can also be a step: 'wait:TEXT' (page text appears), 'until:JS' (expression turns true, e.g. an upload done), 'js:JS' (run once; values returned in results), 'type:SELECTOR|TEXT' (clicks that text box and types into it, replacing what was there; what the box then holds is added to results; use this to fill in anything, never js; password boxes are refused); each wait gives up after 45 s (5 min when files are given) and then returns the page's address, title and text; stepWait sets your own limit for them in seconds (5 to 300). files are absolute paths of photos/videos the page gets when it opens a file chooser (e.g. after clicking X's Add media). Instagram pages are read only: steps, clicks and pressing scripts are refused there for every site value. Fansly is skipped while the VPN is off. Several calls can run at once (up to 3 pages; calls on the same account take turns). The person can pause an account: the call then waits. They can also switch things off in Settings, AI on Websites (all of it, clicking and typing, Instagram chats): the error then says so; ask them, never look for another way. On every site, a page that is only an 'are you human' check (Cloudflare and the like) opens by itself in a window for the person, and this call waits up to wait seconds (default 600) until it is passed; the answer then has handedOff true. ok false with stillBlocked means nobody passed it: the text is not the page you asked for, so say so and never treat it as read. ok false with handedOff but no stillBlocked: the check is passed now, so check clicked, then ask again. If the answer has interrupted true, they left userNote: follow it before doing anything else there, and check stepsDone and clicked so nothing is done twice.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "site": {"type": "string"},
                "account": {"type": "string"},
                "url": {"type": "string"},
                "steps": {"type": "array", "items": {"type": "string"}},
                "script": {"type": "string"},
                "seconds": {"type": "integer"},
                "shot": {"type": "boolean"},
                "clicks": {"type": "array", "items": {"type": "string"}},
                "files": {"type": "array", "items": {"type": "string"}},
                "waitText": {"type": "string"},
                "hold": {"type": "integer"},
                "wait": {"type": "integer"},
                "stepWait": {"type": "integer"},
            },
            "required": ["site", "url"],
            "additionalProperties": False,
        },
    },
    {
        "name": "frequency_handoff",
        "description": "Ask the person to do something by hand on a live page. For profile3 and profile4 the page you were on becomes a real tab of that profile (the same page, not a copy) with your message above it; for other sites a small Frequency window shows the page. Either way they can click and type, and there is a note field and a Done button. message is shown in full (up to 1000 characters): write exact numbered steps. A macOS notification is posted and their keyboard focus is not taken. This call waits until Done (default 600 s, max 1800) and returns ok, the final url, the page text and userNote. userPictures, when present, lists full paths of screenshots the person pasted into the note: open and look at every one before going on. site is usually profile3 or profile4; both open the page as a real tab of that profile.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "site": {"type": "string"},
                "url": {"type": "string"},
                "message": {"type": "string"},
                "account": {"type": "string"},
                "wait": {"type": "integer"},
                "shot": {"type": "boolean"},
            },
            "required": ["site", "url", "message"],
            "additionalProperties": False,
        },
    },
    {
        "name": "frequency_mail",
        "description": "Read-only search across synced emails in Frequency (Gmail and IMAP). account matches email or display name case-insensitively; query splits up to 8 whitespace tokens matched against synced subject, sender, and body text (unhydrated bodies are not matched by query until fetched); sinceMS/untilMS filter by epoch milliseconds; limit is 1-100; messageID fetches one specific email directly (ignoring other filters). Hydrates up to 8 unhydrated bodies on demand and returns unhydratedCount if any remain unhydrated. Never opens tabs or brings Frequency forward.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "account": {"type": "string"},
                "query": {"type": "string"},
                "sinceMS": {"type": "integer"},
                "untilMS": {"type": "integer"},
                "limit": {"type": "integer"},
                "messageID": {"type": "integer"},
                "includeBody": {"type": "boolean"},
            },
            "additionalProperties": False,
        },
    },
]


OUT = threading.Lock()


def send(msg):
    with OUT:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()


def ask(args):
    done = subprocess.run([AGENT, *args], capture_output=True, text=True)
    raw = (done.stdout or done.stderr or "").strip()
    try:
        body = json.loads(raw) if raw else {"ok": False, "error": "Frequency didn't answer."}
    except json.JSONDecodeError:
        body = {"ok": False, "error": raw or "Frequency didn't answer."}
    text = json.dumps(body, indent=2)
    return {"content": [{"type": "text", "text": text}], "isError": not body.get("ok", False)}


def call(name, args):
    if name == "frequency_accounts":
        return ask(["accounts"])
    if name == "frequency_read":
        cmd = ["read", "--site", str(args.get("site", "")), "--url", str(args.get("url", ""))]
        if args.get("account"):
            cmd += ["--account", str(args["account"])]
        for step in args.get("steps") or []:
            cmd += ["--step", str(step)]
        if args.get("script"):
            cmd += ["--script", str(args["script"])]
        if args.get("shot"):
            cmd += ["--shot"]
        for f in args.get("files") or []:
            cmd += ["--file", str(f)]
        for c in args.get("clicks") or []:
            cmd += ["--click", str(c)]
        if args.get("waitText"):
            cmd += ["--wait-text", str(args["waitText"])]
        if args.get("hold"):
            cmd += ["--hold", str(args["hold"])]
        if args.get("stepWait"):
            cmd += ["--step-wait", str(args["stepWait"])]
        if args.get("seconds"):
            cmd += ["--seconds", str(args["seconds"])]
        if args.get("wait"):
            cmd += ["--wait", str(args["wait"])]
        return ask(cmd)
    if name == "frequency_handoff":
        cmd = ["handoff", "--site", str(args.get("site", "")), "--url", str(args.get("url", "")),
               "--message", str(args.get("message", ""))]
        if args.get("account"):
            cmd += ["--account", str(args["account"])]
        if args.get("shot"):
            cmd += ["--shot"]
        if args.get("wait"):
            cmd += ["--wait", str(args["wait"])]
        return ask(cmd)
    if name == "frequency_mail":
        def bad(msg):
            return {"content": [{"type": "text", "text": json.dumps({"ok": False, "error": msg})}], "isError": True}
        def strict_int(key, min_val=None, max_val=None):
            val = args.get(key)
            if val is None:
                return None, None
            if isinstance(val, bool) or not isinstance(val, int):
                return None, bad(f"Invalid integer for {key}")
            if min_val is not None and val < min_val:
                return None, bad(f"{key} must be >= {min_val}")
            if max_val is not None and val > max_val:
                return None, bad(f"{key} must be <= {max_val}")
            return val, None

        cmd = ["mail"]
        if "account" in args and args["account"] is not None:
            if not isinstance(args["account"], str):
                return bad("account must be a string")
            if args["account"]:
                cmd += ["--account", args["account"]]
        if "query" in args and args["query"] is not None:
            if not isinstance(args["query"], str):
                return bad("query must be a string")
            if args["query"]:
                cmd += ["--query", args["query"]]
        since_ms, err = strict_int("sinceMS", min_val=0)
        if err:
            return err
        if since_ms is not None and since_ms > 0:
            cmd += ["--since-ms", str(since_ms)]
        until_ms, err = strict_int("untilMS", min_val=0)
        if err:
            return err
        if until_ms is not None and until_ms > 0:
            cmd += ["--until-ms", str(until_ms)]
        if since_ms is not None and until_ms is not None and since_ms > 0 and until_ms > 0 and since_ms > until_ms:
            return bad("sinceMS must be <= untilMS")
        limit, err = strict_int("limit", min_val=1, max_val=100)
        if err:
            return err
        if limit is not None:
            cmd += ["--limit", str(limit)]
        msg_id, err = strict_int("messageID", min_val=1)
        if err:
            return err
        if msg_id is not None:
            cmd += ["--message-id", str(msg_id)]
        if "includeBody" in args and args["includeBody"] is not None:
            if not isinstance(args["includeBody"], bool):
                return bad("includeBody must be a boolean")
            if args["includeBody"] is False:
                cmd += ["--no-body"]
        return ask(cmd)
    return {"content": [{"type": "text", "text": "Unknown tool."}], "isError": True}


def answer(mid, name, args):
    try:
        result = call(name, args)
    except Exception as e:
        result = {"content": [{"type": "text", "text": f"Frequency couldn't be asked: {e}"}], "isError": True}
    send({"jsonrpc": "2.0", "id": mid, "result": result})


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            continue
        mid = msg.get("id")
        method = msg.get("method")
        if method == "initialize" and mid is not None:
            version = (msg.get("params") or {}).get("protocolVersion") or "2024-11-05"
            send({"jsonrpc": "2.0", "id": mid, "result": {
                "protocolVersion": version,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "frequency", "version": "1"},
            }})
        elif method == "tools/list" and mid is not None:
            send({"jsonrpc": "2.0", "id": mid, "result": {"tools": TOOLS}})
        elif method == "tools/call" and mid is not None:
            params = msg.get("params") or {}
            # Each call waits on its own thread, so one long task doesn't hold up the next.
            threading.Thread(target=answer, args=(mid, params.get("name"), params.get("arguments") or {})).start()
        elif mid is not None:
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "Method not found"}})


if __name__ == "__main__":
    main()
