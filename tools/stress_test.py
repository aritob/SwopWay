from __future__ import annotations

import argparse
import asyncio
import json
import statistics
import time
from pathlib import Path

import httpx

from gateway.claude.config_store import snapshot
from tools.smoke_test import validate_loopback
from gateway.claude.secrets import validate_master_key


PROMPT = "Give one concise sentence explaining why stable retries matter."


def _payload(alias: str, *, stream: bool, max_tokens: int = 600) -> dict[str, object]:
    return {
        "model": alias,
        "stream": stream,
        "max_tokens": max_tokens,
        "thinking": {"type": "enabled", "budget_tokens": 256},
        "messages": [{"role": "user", "content": PROMPT}],
    }


async def _non_stream(
    client: httpx.AsyncClient,
    semaphore: asyncio.Semaphore,
    alias: str,
) -> float:
    async with semaphore:
        started = time.perf_counter()
        response = await client.post("/v1/messages", json=_payload(alias, stream=False))
        response.raise_for_status()
        types = {block.get("type") for block in response.json().get("content", [])}
        if "text" not in types:
            raise RuntimeError(f"{alias}: non-stream response has no text: {sorted(types)}")
        return time.perf_counter() - started


async def _stream(
    client: httpx.AsyncClient,
    semaphore: asyncio.Semaphore,
    alias: str,
) -> float:
    async with semaphore:
        started = time.perf_counter()
        event_types: set[str] = set()
        async with client.stream("POST", "/v1/messages", json=_payload(alias, stream=True)) as response:
            response.raise_for_status()
            async for line in response.aiter_lines():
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
                if isinstance(event_type, str):
                    event_types.add(event_type)
                delta_type = event.get("delta", {}).get("type")
                if isinstance(delta_type, str):
                    event_types.add(delta_type)
        if "text_delta" not in event_types or "message_stop" not in event_types:
            raise RuntimeError(f"{alias}: incomplete stream events: {sorted(event_types)}")
        return time.perf_counter() - started


async def _cancel_stream(client: httpx.AsyncClient, alias: str) -> None:
    async with client.stream("POST", "/v1/messages", json=_payload(alias, stream=True)) as response:
        response.raise_for_status()
        async for line in response.aiter_lines():
            if line.startswith("data:"):
                break


async def _run(args: argparse.Namespace) -> int:
    validate_loopback(args.base_url)
    state = snapshot(args.config)
    config = state.config
    headers = {
        "authorization": f"Bearer {validate_master_key(state.payload.get('master_key'))}",
        "anthropic-version": "2023-06-01",
    }

    limits = httpx.Limits(max_connections=12, max_keepalive_connections=6)
    async with httpx.AsyncClient(
        base_url=args.base_url,
        trust_env=False,
        headers=headers,
        timeout=httpx.Timeout(180.0, connect=10.0),
        limits=limits,
    ) as client:
        health = await client.get("/health/readiness")
        health.raise_for_status()
        if health.json()["status"] != "healthy":
            raise SystemExit("stress test requires all models ready")

        unauthorized = await client.get("/v1/models", headers={"authorization": "Bearer wrong"})
        invalid_model = await client.post("/v1/messages", json={"model": "unknown", "messages": []})
        if unauthorized.status_code != 401:
            raise RuntimeError(f"expected 401 for invalid auth, got {unauthorized.status_code}")
        if invalid_model.status_code != 400:
            raise RuntimeError(f"expected 400 for unknown model, got {invalid_model.status_code}")

        semaphore = asyncio.Semaphore(args.concurrency)
        non_stream_tasks = [
            _non_stream(client, semaphore, alias)
            for _ in range(args.repeat)
            for alias in config.model_aliases
        ]
        stream_tasks = [
            _stream(client, semaphore, alias)
            for _ in range(args.stream_repeat)
            for alias in config.model_aliases
        ]
        results = await asyncio.gather(
            *non_stream_tasks,
            *stream_tasks,
            return_exceptions=True,
        )
        failures = [result for result in results if isinstance(result, Exception)]
        latencies = [result for result in results if isinstance(result, float)]
        if failures:
            for failure in failures:
                print(f"failure\t{type(failure).__name__}\t{failure}")
            return 1

        await _cancel_stream(client, config.model_aliases[0])
        await asyncio.sleep(1)
        health_after = await client.get("/health/readiness")
        health_after.raise_for_status()

        print(f"health\t{health.status_code}\t{health_after.status_code}")
        print(f"auth\t401\tinvalid_model\t400")
        print(f"requests\t{len(results)}\tconcurrency={args.concurrency}")
        print(
            f"latency_seconds\tmin={min(latencies):.2f}"
            f"\tmedian={statistics.median(latencies):.2f}"
            f"\tmax={max(latencies):.2f}"
        )
        print("cancellation\tclosed_and_gateway_healthy")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Stress-test the thin gateway")
    parser.add_argument("--base-url", default="http://127.0.0.1:4100")
    parser.add_argument("--config", type=Path, default=Path("config/config.thin.yaml"))
    parser.add_argument("--repeat", type=int, default=3)
    parser.add_argument("--stream-repeat", type=int, default=2)
    parser.add_argument("--concurrency", type=int, default=4)
    return parser


def main() -> int:
    return asyncio.run(_run(build_parser().parse_args()))


if __name__ == "__main__":
    raise SystemExit(main())

