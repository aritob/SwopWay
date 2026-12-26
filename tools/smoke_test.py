from __future__ import annotations

import argparse
import json
import ipaddress
from pathlib import Path

import httpx

from gateway.claude.config_store import snapshot
from gateway.claude.secrets import validate_master_key


PROMPT = "Compare 17 and 29. Explain the reasoning briefly, then give the answer."


def validate_loopback(address):
    url = httpx.URL(address)
    if url.scheme not in ("http", "https") or url.userinfo or url.query or url.fragment:
        raise ValueError("Invalid local gateway URL")
    if url.host != "localhost" and not ipaddress.ip_address(url.host).is_loopback:
        raise ValueError("Only loopback addresses may receive the local master key")


def _headers(master_key: str) -> dict[str, str]:
    return {
        "authorization": f"Bearer {master_key}",
        "anthropic-version": "2023-06-01",
        "content-type": "application/json",
    }


def _message_payload(alias: str, *, stream: bool) -> dict[str, object]:
    return {
        "model": alias,
        "stream": stream,
        "max_tokens": 400,
        "thinking": {"type": "enabled", "budget_tokens": 256},
        "messages": [{"role": "user", "content": PROMPT}],
    }


def _stream_stats(response: httpx.Response) -> dict[str, object]:
    found: list[str] = []
    stop_reason = None
    thinking_chars = 0
    text_chars = 0
    for line in response.iter_lines():
        if not line.startswith("data:"):
            continue
        raw = line[5:].strip()
        if not raw or raw == "[DONE]":
            continue
        try:
            event = json.loads(raw)
        except json.JSONDecodeError:
            continue
        event_type = event.get("type")
        if isinstance(event_type, str) and event_type not in found:
            found.append(event_type)
        block_type = event.get("content_block", {}).get("type")
        if isinstance(block_type, str) and block_type not in found:
            found.append(block_type)
        delta_type = event.get("delta", {}).get("type")
        if isinstance(delta_type, str) and delta_type not in found:
            found.append(delta_type)
        delta = event.get("delta")
        if isinstance(delta, dict):
            if delta.get("type") == "thinking_delta":
                thinking_chars += len(str(delta.get("thinking", "")))
            elif delta.get("type") == "text_delta":
                text_chars += len(str(delta.get("text", "")))
            if delta.get("stop_reason"):
                stop_reason = delta["stop_reason"]
    return {
        "types": found,
        "stop_reason": stop_reason,
        "thinking_chars": thinking_chars,
        "text_chars": text_chars,
    }


def _tool_roundtrip(
    client: httpx.Client,
    headers: dict[str, str],
    alias: str,
) -> dict[str, object]:
    tools = [
        {
            "name": "get_value",
            "description": "Return the requested value.",
            "input_schema": {
                "type": "object",
                "properties": {"value": {"type": "string"}},
                "required": ["value"],
            },
        }
    ]
    first_messages = [
        {
            "role": "user",
            "content": "Call get_value exactly once with value 42. Do not answer directly.",
        }
    ]
    first = client.post(
        "/v1/messages",
        headers=headers,
        json={
            "model": alias,
            "max_tokens": 400,
            "thinking": {"type": "enabled", "budget_tokens": 256},
            "tools": tools,
            "messages": first_messages,
        },
        timeout=180.0,
    )
    first.raise_for_status()
    content = first.json().get("content", [])
    tool_uses = [block for block in content if block.get("type") == "tool_use"]
    if not tool_uses:
        raise SystemExit(f"{alias}: model did not emit tool_use")
    tool_id = tool_uses[0].get("id")
    if not isinstance(tool_id, str) or not tool_id:
        raise SystemExit(f"{alias}: tool_use is missing an id")

    second = client.post(
        "/v1/messages",
        headers=headers,
        json={
            "model": alias,
            "max_tokens": 400,
            "thinking": {"type": "enabled", "budget_tokens": 256},
            "tools": tools,
            "messages": [
                *first_messages,
                {"role": "assistant", "content": content},
                {
                    "role": "user",
                    "content": [{"type": "tool_result", "tool_use_id": tool_id, "content": "42"}],
                },
            ],
        },
        timeout=180.0,
    )
    second.raise_for_status()
    second_types = [block.get("type") for block in second.json().get("content", [])]
    if "text" not in second_types:
        raise SystemExit(f"{alias}: tool result did not produce text: {second_types}")
    return {"tool_id": tool_id, "second_types": second_types}


def main() -> int:
    parser = argparse.ArgumentParser(description="Smoke-test the thin gateway")
    parser.add_argument("--base-url", default="http://127.0.0.1:4100")
    parser.add_argument("--config", type=Path, default=Path("config/config.thin.yaml"))
    parser.add_argument("--live", action="store_true", help="also call all three upstream models")
    parser.add_argument("--tools", action="store_true", help="also run a tool-use round trip")
    parser.add_argument("--available", nargs="+", help="exact ordered available aliases for degraded mode")
    args = parser.parse_args()

    validate_loopback(args.base_url)
    state = snapshot(args.config)
    config = state.config
    headers = _headers(validate_master_key(state.payload.get('master_key')))

    with httpx.Client(base_url=args.base_url, timeout=30.0, trust_env=False) as client:
        health = client.get("/health/readiness")
        health.raise_for_status()
        print(f"health\t{health.status_code}\t{health.json().get('gateway')}")

        models = client.get("/v1/models", headers=headers)
        models.raise_for_status()
        aliases = [entry["id"] for entry in models.json().get("data", [])]
        print(f"models\t{','.join(aliases)}")
        expected = args.available or list(config.model_aliases)
        status = "degraded" if args.available else "healthy"
        if args.available and not set(expected) < set(config.models):
            raise SystemExit("expected a proper subset")
        summary = health.json()
        if (summary.get("gateway") != "thin" or summary.get("models") != len(config.models)
                or summary.get("available") != len(expected)
                or summary.get("unavailable") != len(config.models) - len(expected)):
            raise SystemExit("unexpected readiness counts")
        if aliases != expected or summary["status"] != status:
            raise SystemExit("model aliases do not match configuration")
        if not args.live:
            return 0

        for alias in aliases:
            count_response = client.post(
                "/v1/messages/count_tokens",
                headers=headers,
                json={"model": alias, "messages": [{"role": "user", "content": PROMPT}]},
            )
            count_response.raise_for_status()
            print(f"count_tokens\t{alias}\t{count_response.json().get('input_tokens')}")

        for alias in aliases:
            response = client.post(
                "/v1/messages",
                headers=headers,
                json=_message_payload(alias, stream=False),
                timeout=180.0,
            )
            response.raise_for_status()
            content_types = [block.get("type") for block in response.json().get("content", [])]
            if "thinking" not in content_types or "text" not in content_types:
                raise SystemExit(f"{alias}: unexpected non-stream content types {content_types}")
            print(f"non_stream\t{alias}\t{','.join(content_types)}")

            if args.tools:
                tool_result = _tool_roundtrip(client, headers, alias)
                print(
                    f"tools\t{alias}\t{tool_result['tool_id']}"
                    f"\t{','.join(tool_result['second_types'])}"
                )

            with client.stream(
                "POST",
                "/v1/messages",
                headers=headers,
                json=_message_payload(alias, stream=True),
                timeout=180.0,
            ) as stream_response:
                stream_response.raise_for_status()
                stream_stats = _stream_stats(stream_response)
            event_types = stream_stats["types"]
            if "thinking_delta" not in event_types or "text_delta" not in event_types:
                raise SystemExit(f"{alias}: unexpected stream stats {stream_stats}")
            print(
                f"stream\t{alias}\t{','.join(event_types)}"
                f"\tstop={stream_stats['stop_reason']}"
                f"\tthinking_chars={stream_stats['thinking_chars']}"
                f"\ttext_chars={stream_stats['text_chars']}"
            )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())

