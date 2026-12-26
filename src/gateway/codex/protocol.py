"""Bounded request decoding and Responses protocol validation."""

from __future__ import annotations

import gzip
import io
import json
import zlib
from typing import Any, Mapping

from .routing import Route


class RequestError(ValueError):
    def __init__(self, status: int, code: str, message: str) -> None:
        super().__init__(message)
        self.status = status
        self.code = code
        self.message = message


class _ObjectPairs:
    __slots__ = ("pairs",)

    def __init__(self, pairs: list[tuple[str, Any]]) -> None:
        self.pairs = pairs


def decode_bounded(raw: bytes, content_encoding: str | None, max_bytes: int) -> bytes:
    if not isinstance(raw, (bytes, bytearray)):
        raise RequestError(400, "invalid_body", "request body is not bytes")
    data = bytes(raw)
    encoding = (content_encoding or "").strip().lower()
    if encoding in ("", "identity"):
        if len(data) > max_bytes:
            raise RequestError(413, "request_too_large", "request body exceeds the limit")
        return data
    encodings = [part.strip() for part in encoding.split(",") if part.strip()]
    if len(encodings) != 1:
        raise RequestError(415, "unsupported_content_encoding", "multiple content encodings are not supported")
    enc = encodings[0]
    try:
        if enc in ("gzip", "x-gzip"):
            with gzip.GzipFile(fileobj=io.BytesIO(data)) as gz:
                out = gz.read(max_bytes + 1)
            if len(out) > max_bytes:
                raise RequestError(413, "request_too_large", "decoded request body exceeds the limit")
            return out
        if enc == "deflate":
            last_error: Exception | None = None
            for wbits in (zlib.MAX_WBITS, -zlib.MAX_WBITS):
                try:
                    dobj = zlib.decompressobj(wbits)
                    out = dobj.decompress(data, max_bytes + 1)
                    if len(out) > max_bytes or dobj.unconsumed_tail:
                        raise RequestError(413, "request_too_large", "decoded request body exceeds the limit")
                    tail = dobj.flush()
                    if len(out) + len(tail) > max_bytes:
                        raise RequestError(413, "request_too_large", "decoded request body exceeds the limit")
                    return out + tail
                except RequestError:
                    raise
                except zlib.error as exc:
                    last_error = exc
                    continue
            raise RequestError(400, "invalid_encoding", "request content encoding is invalid") from last_error
    except RequestError:
        raise
    except (OSError, EOFError, zlib.error) as exc:
        raise RequestError(400, "invalid_encoding", "request content encoding is invalid") from exc
    raise RequestError(415, "unsupported_content_encoding", "unsupported request content encoding")


def _to_plain(node: Any, *, top: bool = False) -> Any:
    if isinstance(node, _ObjectPairs):
        result: dict[str, Any] = {}
        duplicates: list[str] = []
        for key, value in node.pairs:
            if key in result:
                duplicates.append(key)
            result[key] = _to_plain(value)
        if top and "model" in duplicates:
            raise RequestError(400, "duplicate_model", "request must contain exactly one model field")
        if top:
            # Any duplicate top-level field is ambiguous; reject it explicitly.
            if duplicates:
                raise RequestError(400, "duplicate_field", "request contains duplicate top-level fields")
        return result
    if isinstance(node, list):
        return [_to_plain(item) for item in node]
    return node


def parse_json_object(raw: bytes) -> dict[str, Any]:
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise RequestError(400, "invalid_json", "request body is not valid UTF-8") from exc
    try:
        parsed = json.loads(text, object_pairs_hook=_ObjectPairs)
    except (json.JSONDecodeError, ValueError) as exc:
        raise RequestError(400, "invalid_json", "request body is not valid JSON") from exc
    if not isinstance(parsed, _ObjectPairs):
        raise RequestError(400, "invalid_request", "request body must be a JSON object")
    body = _to_plain(parsed, top=True)
    if not isinstance(body, dict):
        raise RequestError(400, "invalid_request", "request body must be a JSON object")
    model = body.get("model")
    if not isinstance(model, str) or not model.strip():
        raise RequestError(400, "invalid_model", "request must contain a non-empty model string")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in model):
        raise RequestError(400, "invalid_model", "model field is invalid")
    if model != model.strip():
        raise RequestError(400, "invalid_model", "model field must not contain surrounding whitespace")
    if "stream" in body and not isinstance(body.get("stream"), bool):
        raise RequestError(400, "invalid_request", "stream field must be boolean")
    return body


HOSTED_TOOL_TYPES = frozenset(
    {
        "web_search",
        "web_search_preview",
        "web_search_preview_2025_03_11",
        "file_search",
        "computer_use_preview",
        "computer",
        "code_interpreter",
        "image_generation",
        "mcp_hosted",
    }
)


def _iter_items(value: Any):
    if isinstance(value, list):
        for item in value:
            yield item
    elif isinstance(value, dict):
        yield value


def validate_responses_body(body: dict[str, Any], route: Route) -> dict[str, Any]:
    previous = body.get("previous_response_id")
    if previous:
        raise RequestError(
            400,
            "unsupported_previous_response_id",
            "previous_response_id is not portable across providers; send the full history without it",
        )
    conversation = body.get("conversation")
    if conversation:
        raise RequestError(
            400,
            "unsupported_conversation",
            "server-side conversation state is not supported; send the full history without it",
        )
    input_value = body.get("input")
    if isinstance(input_value, list):
        cleaned_input = []
        for item in input_value:
            if isinstance(item, dict):
                # Reasoning items carry provider-bound opaque state. Visible
                # conversation messages and tool call/output pairs remain in
                # the complete stateless history, so omit only the reasoning
                # item instead of forwarding another provider's encrypted state.
                if item.get("type") == "reasoning" and item.get("encrypted_content"):
                    continue
                if item.get("encrypted_content"):
                    raise RequestError(
                        400,
                        "unsupported_nonportable_state",
                        "encrypted content cannot be forwarded to another provider",
                    )
                if isinstance(item.get("content"), list):
                    for part in item["content"]:
                        if isinstance(part, dict) and part.get("encrypted_content"):
                            raise RequestError(
                                400,
                                "unsupported_nonportable_state",
                                "encrypted content cannot be forwarded to another provider",
                            )
            cleaned_input.append(item)
        if len(cleaned_input) != len(input_value):
            body["input"] = cleaned_input
    elif isinstance(input_value, dict) and input_value.get("encrypted_content"):
        raise RequestError(
            400,
            "unsupported_nonportable_state",
            "encrypted content cannot be forwarded to another provider",
        )
    tools = body.get("tools")
    if tools is not None:
        if not isinstance(tools, list):
            raise RequestError(400, "invalid_tools", "tools field must be a list")
        for tool in tools:
            if not isinstance(tool, dict):
                raise RequestError(400, "invalid_tools", "tool entry must be an object")
            tool_type = tool.get("type")
            if isinstance(tool_type, str) and tool_type.lower() in HOSTED_TOOL_TYPES:
                raise RequestError(
                    400,
                    "unsupported_hosted_tool",
                    "provider-hosted tool type is not supported by the gateway: " + tool_type,
                )
    effort = ""
    reasoning = body.get("reasoning")
    if isinstance(reasoning, dict):
        candidate = reasoning.get("effort")
        if isinstance(candidate, str) and candidate:
            effort = candidate
    if not effort:
        candidate = body.get("reasoning_effort")
        if isinstance(candidate, str) and candidate:
            effort = candidate
    if effort and route.supported_efforts and effort not in route.supported_efforts:
        raise RequestError(
            400,
            "unsupported_reasoning_effort",
            "reasoning effort is not supported by this model route: " + effort,
        )
    if "include" in body and body.get("include") is not None and not isinstance(body.get("include"), list):
        raise RequestError(400, "invalid_request", "include field must be a list")
    return body
