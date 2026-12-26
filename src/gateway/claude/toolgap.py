from __future__ import annotations

import copy
from typing import Any


SYNTHETIC_TEXT = "[interrupted] The tool call was cancelled before execution; no output available."
SYNTHETIC_THINKING = "[interrupted] no reasoning available for this cancelled call."


def _ensure_thinking_anthropic(message: dict[str, Any]) -> None:
    content = message.get("content")
    if isinstance(content, list):
        if any(isinstance(block, dict) and block.get("type") == "thinking" for block in content):
            return
        message["content"] = [
            {"type": "thinking", "thinking": SYNTHETIC_THINKING, "signature": "synthetic-sig"},
            *content,
        ]
    elif isinstance(content, str):
        message["content"] = [
            {"type": "thinking", "thinking": SYNTHETIC_THINKING},
            {"type": "text", "text": content},
        ]


def _blocks(message: dict[str, Any]) -> list[dict[str, Any]]:
    content = message.get("content")
    return content if isinstance(content, list) else []


def _fix_anthropic_messages(
    messages: list[dict[str, Any]],
) -> tuple[list[dict[str, Any]], bool]:
    result_ids = {
        block["tool_use_id"]
        for message in messages
        for block in _blocks(message)
        if block.get("type") == "tool_result" and block.get("tool_use_id")
    }

    output: list[dict[str, Any]] = []
    seen_uses: set[str] = set()
    changed = False
    for message in messages:
        role = message.get("role")
        if role == "user":
            orphans = [
                block["tool_use_id"]
                for block in _blocks(message)
                if block.get("type") == "tool_result"
                and block.get("tool_use_id")
                and block["tool_use_id"] not in seen_uses
            ]
            if orphans:
                blocks: list[dict[str, Any]] = [
                    {
                        "type": "thinking",
                        "thinking": SYNTHETIC_THINKING,
                        "signature": "synthetic-sig",
                    }
                ]
                for tool_id in orphans:
                    blocks.append(
                        {
                            "type": "tool_use",
                            "id": tool_id,
                            "name": "synthetic_tool",
                            "input": {},
                        }
                    )
                output.append({"role": "assistant", "content": blocks})
                seen_uses.update(orphans)
                changed = True

        if role == "assistant":
            uses = [block for block in _blocks(message) if block.get("type") == "tool_use"]
            if uses:
                repaired = copy.deepcopy(message)
                _ensure_thinking_anthropic(repaired)
                output.append(repaired)
                for block in uses:
                    seen_uses.add(block["id"])
                dangling = [block["id"] for block in uses if block["id"] not in result_ids]
                if dangling:
                    output.append(
                        {
                            "role": "user",
                            "content": [
                                {
                                    "type": "tool_result",
                                    "tool_use_id": tool_id,
                                    "content": SYNTHETIC_TEXT,
                                }
                                for tool_id in dangling
                            ],
                        }
                    )
                    changed = True
                continue

        output.append(copy.deepcopy(message))
    return output, changed


def _fix_openai_messages(
    messages: list[dict[str, Any]],
) -> tuple[list[dict[str, Any]], bool]:
    result_ids = {
        message["tool_call_id"]
        for message in messages
        if message.get("role") == "tool" and message.get("tool_call_id")
    }

    output: list[dict[str, Any]] = []
    seen_calls: set[str] = set()
    changed = False
    for message in messages:
        role = message.get("role")
        if role == "tool" and message.get("tool_call_id") not in seen_calls:
            tool_id = message["tool_call_id"]
            output.append(
                {
                    "role": "assistant",
                    "reasoning_content": SYNTHETIC_THINKING,
                    "tool_calls": [
                        {
                            "id": tool_id,
                            "type": "function",
                            "function": {"name": "synthetic_tool", "arguments": "{}"},
                        }
                    ],
                }
            )
            seen_calls.add(tool_id)
            changed = True

        if role == "assistant" and message.get("tool_calls"):
            repaired = copy.deepcopy(message)
            if not repaired.get("reasoning_content"):
                repaired["reasoning_content"] = SYNTHETIC_THINKING
            output.append(repaired)
            call_ids = [
                call["id"]
                for call in repaired["tool_calls"]
                if isinstance(call, dict) and call.get("id")
            ]
            seen_calls.update(call_ids)
            dangling = [tool_id for tool_id in call_ids if tool_id not in result_ids]
            for tool_id in dangling:
                output.append(
                    {
                        "role": "tool",
                        "tool_call_id": tool_id,
                        "content": SYNTHETIC_TEXT,
                    }
                )
            if dangling:
                changed = True
            continue

        output.append(copy.deepcopy(message))
    return output, changed


def fix_messages(
    messages: list[dict[str, Any]],
) -> tuple[list[dict[str, Any]], bool]:
    """Repair unmatched Anthropic or OpenAI tool-call history."""
    if not isinstance(messages, list) or not messages:
        return messages, False

    has_anthropic = False
    has_openai = False
    for message in messages:
        if not isinstance(message, dict):
            raise TypeError("each message must be an object")
        if message.get("role") == "tool" or (
            message.get("role") == "assistant" and message.get("tool_calls") is not None
        ):
            has_openai = True
        for block in _blocks(message):
            if block.get("type") in ("tool_use", "tool_result"):
                has_anthropic = True

    if has_openai:
        return _fix_openai_messages(messages)
    if has_anthropic:
        return _fix_anthropic_messages(messages)
    return messages, False

