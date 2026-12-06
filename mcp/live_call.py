#!/usr/bin/env python3
"""One live call to the StockHoursHook MCP server.

Speaks Content-Length JSON-RPC to mcp/server.py and prints the tool name, the
arguments, and the result. A private key is read from a secrets file and placed
only in the server process environment. It is never printed.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
SERVER = ROOT / "mcp" / "server.py"


def load_secret(path: str | None) -> str | None:
    if not path:
        return None
    data = json.loads(pathlib.Path(path).read_text())
    key = data.get("private_key") or data.get("privateKey")
    if not key or not str(key).startswith("0x") or len(str(key)) != 66:
        raise SystemExit("secret file has no usable key")
    return str(key)


def redact(text: str, secret: str | None) -> str:
    if not text:
        return ""
    if secret:
        text = text.replace(secret, "[redacted]")
        body = secret[2:]
        text = text.replace(body, "[redacted]")
    return text


def encode(payload: dict) -> bytes:
    body = json.dumps(payload, separators=(",", ":")).encode()
    return f"Content-Length: {len(body)}\r\n\r\n".encode() + body


def read_message(stream) -> dict | None:
    headers: dict[bytes, bytes] = {}
    while True:
        line = stream.readline()
        if line == b"":
            return None
        if line in (b"\r\n", b"\n"):
            break
        if b":" not in line:
            continue
        name, value = line.split(b":", 1)
        headers[name.strip().lower()] = value.strip()
    length = int(headers.get(b"content-length", b"0"))
    if length <= 0:
        return None
    body = stream.read(length)
    if len(body) < length:
        return None
    return json.loads(body.decode())


def send(proc, payload: dict) -> dict | None:
    assert proc.stdin is not None and proc.stdout is not None
    proc.stdin.write(encode(payload))
    proc.stdin.flush()
    return read_message(proc.stdout)


def main() -> int:
    parser = argparse.ArgumentParser(description="Call one StockHoursHook MCP tool.")
    parser.add_argument("--rpc", required=True)
    parser.add_argument("--deployment", required=True)
    parser.add_argument("--secret-file", default=None)
    parser.add_argument("--unlocked", default=None, help="Anvil account. No key is read.")
    parser.add_argument("--list", action="store_true", help="Print the tool list and exit.")
    parser.add_argument("tool", nargs="?")
    parser.add_argument("arguments", nargs="?", default="{}")
    args = parser.parse_args()
    if not args.list and not args.tool:
        parser.error("pass a tool name, or --list")

    secret = load_secret(args.secret_file)
    env = os.environ.copy()
    for name in ("PRIVATE_KEY", "MAKER_KEY", "MCP_PRIVATE_KEY"):
        env.pop(name, None)
    env["MCP_RPC_URL"] = args.rpc
    env["MCP_DEPLOYMENT"] = args.deployment
    if args.unlocked:
        env["MCP_UNLOCKED_ADDRESS"] = args.unlocked
    elif secret:
        env["MCP_PRIVATE_KEY"] = secret

    proc = subprocess.Popen(
        [sys.executable, str(SERVER)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
    )
    try:
        init = send(
            proc,
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "sofinance-team", "version": "1"}},
            },
        )
        if init is None:
            err = redact(proc.stderr.read().decode() if proc.stderr else "", secret)
            print(err or "MCP server closed during initialize", file=sys.stderr)
            return 1
        assert proc.stdin is not None
        proc.stdin.write(encode({"jsonrpc": "2.0", "method": "notifications/initialized"}))
        proc.stdin.flush()
        if args.list:
            listed = send(proc, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
            text = format_list(listed)
        else:
            try:
                arguments = json.loads(args.arguments)
            except json.JSONDecodeError as exc:
                print(f"arguments are not JSON: {exc}", file=sys.stderr)
                return 2
            called = send(
                proc,
                {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": args.tool, "arguments": arguments}},
            )
            text = format_call(args.tool, arguments, called)
        sys.stdout.write(redact(text, secret))
        if not text.endswith("\n"):
            sys.stdout.write("\n")
        return 0
    finally:
        if proc.stdin:
            proc.stdin.close()
        proc.terminate()
        try:
            proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            proc.kill()


def format_list(message: dict | None) -> str:
    if not message or "result" not in message:
        return "tools/list failed\n" + json.dumps(message, indent=2)
    lines = ["MCP tools/list", "server stock-hours-hook"]
    for tool in message["result"].get("tools") or []:
        lines.append(f"  {tool['name']}")
        lines.append(f"    {tool.get('description', '')}")
    return "\n".join(lines) + "\n"


def format_call(name: str, arguments: dict, message: dict | None) -> str:
    lines = [f"MCP tools/call  {name}", "arguments"]
    if not arguments:
        lines.append("  {}")
    else:
        for key, value in arguments.items():
            lines.append(f"  {key}: {json.dumps(value)}")
    if not message or "result" not in message:
        lines.append("error")
        lines.append(json.dumps(message, indent=2))
        return "\n".join(lines) + "\n"
    result = message["result"]
    content = result.get("content") or []
    raw = content[0].get("text", "") if content else ""
    lines.append("error" if result.get("isError") else "result")
    try:
        payload = json.loads(raw)
    except json.JSONDecodeError:
        lines.append(raw)
        return "\n".join(lines) + "\n"
    lines.extend(flatten(payload))
    return "\n".join(lines) + "\n"


def flatten(value, prefix: str = "  ") -> list[str]:
    if not isinstance(value, dict):
        return [prefix + json.dumps(value)]
    lines = []
    for key, item in value.items():
        if isinstance(item, dict):
            lines.append(f"{prefix}{key}")
            lines.extend(flatten(item, prefix + "  "))
        else:
            lines.append(f"{prefix}{key}: {json.dumps(item)}")
    return lines


if __name__ == "__main__":
    sys.exit(main())
