#!/usr/bin/env python3
"""Scripted OpenAI-compatible model for the App Store demo dashboard.

Hermes talks to this like any custom provider (model.provider: custom), so the
real agent loop, tools and session store produce every chat; only the model's
words come from the script. A reply is chosen by the newest user message:
the script entry whose "match" text it contains (and, with "system_has", whose
text the system prompt holds, so each bot in a room answers in its own words,
and with "also", every one of those texts too),
then the step numbered by how many tool results follow that message. Entries
come from "chats", "bots" and "replies" (turns sent live, never seeded). Anything unmatched (titles, memory
reviews, compression) gets a short neutral answer so Hermes never stalls.

Standard library only. Usage: llm_stub.py SCRIPT.json [PORT]
"""

import json
import os
import re
import sys
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODEL = "hermes-4-405b"


sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from demo_script import load as load_script  # noqa: E402


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return " ".join(p.get("text", "") for p in content if isinstance(p, dict))
    return ""


def pick_step(script, messages):
    last_user = None
    for i, m in enumerate(messages):
        if m.get("role") == "user":
            last_user = i
    if last_user is None:
        return {"content": "Okay."}
    prompt = text_of(messages[last_user].get("content")).lower()
    system = " ".join(text_of(m.get("content")) for m in messages if m.get("role") == "system").lower()
    tool_results = sum(1 for m in messages[last_user + 1:] if m.get("role") == "tool")
    # A bot's chat keeps the fixed "Bot Chat" title.
    entries = (script.get("chats", []) + [dict(bot, title="Bot Chat") for bot in script.get("bots", [])]
               + script.get("replies", []))
    for entry in entries:
        for turn in entry.get("turns", []):
            # "system_has" picks one bot's answer when several hear the same
            # words (a room): its text must be in that bot's system prompt.
            if turn.get("system_has") and turn["system_has"].lower() not in system:
                continue
            # "also": more words the newest user message must hold, for a
            # turn whose match words are shared (each workstream's task
            # starts with the plugin's same brief).
            if turn["match"].lower() in prompt and all(w.lower() in prompt for w in turn.get("also", [])):
                steps = turn["steps"]
                # Title requests quote the first exchange; answer with the title.
                if "title" in system and entry.get("title") and len(messages) <= 3:
                    return {"content": entry["title"]}
                return steps[min(tool_results, len(steps) - 1)]
    if "title" in system:
        return {"content": "New chat"}
    return {"content": script.get("fallback", "Done.")}


LINK_SLOT = re.compile(r"\{link:(W\d+)\}")


def with_links(step, messages):
    """A step's "{link:W1}" becomes W1's work link as the plugin wrote it
    in this request (a tool result or a work update): "[Open W1](conduit://
    session/...) @session:...", which Conduit draws as W1's card. The
    session ids only exist at run time, so the script can't spell them."""
    content = step.get("content") or ""
    if "{link:" not in content:
        return step
    texts = [text_of(m.get("content")) for m in reversed(messages)]

    def link(match):
        ref = match.group(1)
        found = re.compile(r"\[Open " + ref + r"\]\(conduit://session/[^)\s]+\)(?: @session:[A-Za-z0-9_-]+)?")
        return next((m.group(0) for t in texts for m in [found.search(t)] if m), ref)

    return dict(step, content=LINK_SLOT.sub(link, content))


def chunk(delta, finish=None):
    return {
        "id": "chatcmpl-" + uuid.uuid4().hex[:12],
        "object": "chat.completion.chunk",
        "created": int(time.time()),
        "model": MODEL,
        "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
    }


def tool_calls_of(step):
    calls = []
    for n, call in enumerate(step.get("tool_calls", [])):
        calls.append({
            "index": n,
            "id": "call_" + uuid.uuid4().hex[:16],
            "type": "function",
            "function": {"name": call["name"], "arguments": json.dumps(call.get("arguments", {}))},
        })
    return calls


def words(text, size=12):
    for start in range(0, len(text), size):
        yield text[start:start + size]


class Handler(BaseHTTPRequestHandler):
    script = {}
    delay = 0.0

    def log_message(self, *args):
        pass

    def send_json(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            self.send_json(200, {"object": "list", "data": [
                {"id": MODEL, "object": "model", "owned_by": "conduit-demo", "context_length": 131072}
            ]})
        else:
            self.send_json(404, {"error": "not found"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length) or b"{}")
        if not self.path.rstrip("/").endswith("/chat/completions"):
            self.send_json(404, {"error": "not found"})
            return
        dump = os.environ.get("STUB_DUMP_TOOLS")
        if dump and body.get("tools") and not os.path.exists(dump):
            with open(dump, "w", encoding="utf-8") as f:
                json.dump(body["tools"], f, indent=1)
        step = with_links(pick_step(self.script, body.get("messages", [])), body.get("messages", []))
        calls = tool_calls_of(step)
        finish = "tool_calls" if calls else "stop"
        usage = {"prompt_tokens": 1800, "completion_tokens": 240, "total_tokens": 2040}
        if not body.get("stream"):
            message = {"role": "assistant", "content": step.get("content", "")}
            if step.get("reasoning"):
                message["reasoning_content"] = step["reasoning"]
            if calls:
                message["tool_calls"] = [{k: v for k, v in c.items() if k != "index"} for c in calls]
            self.send_json(200, {
                "id": "chatcmpl-" + uuid.uuid4().hex[:12], "object": "chat.completion",
                "created": int(time.time()), "model": MODEL,
                "choices": [{"index": 0, "message": message, "finish_reason": finish}],
                "usage": usage,
            })
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()

        delay = float(step.get("delay", self.delay))

        def emit(obj):
            self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n")
            self.wfile.flush()
            if delay:
                time.sleep(delay)

        emit(chunk({"role": "assistant", "content": ""}))
        for piece in words(step.get("reasoning", "")):
            emit(chunk({"reasoning_content": piece}))
        for piece in words(step.get("content", "")):
            emit(chunk({"content": piece}))
        if calls:
            emit(chunk({"tool_calls": calls}))
        final = chunk({}, finish)
        final["usage"] = usage
        emit(final)
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()


def main():
    Handler.script = load_script(sys.argv[1])
    Handler.delay = float(Handler.script.get("stream_delay", 0.0))
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 8765
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()


if __name__ == "__main__":
    main()
