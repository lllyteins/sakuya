#!/usr/bin/env python3
"""WeChat 4.x local export -> daily + 30-min silence chunks -> DeepSeek 09s cold-start."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import unicodedata
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

NOISE_RE = re.compile(r"^(\[[^\]]+\]|哈哈+|嗯+|好+的?|哦+|收到|ok|OK|👍|👌|\s)+$")
THIRTY_MIN_MS = 30 * 60 * 1000


def is_noise_message(text: str) -> bool:
    t = text.strip()
    if len(t) < 2:
        return True
    return bool(NOISE_RE.match(t))


def normalize_message(msg: dict[str, Any]) -> dict[str, Any]:
    """Accept both {text, timestamp_ms} and WeChat chatlog {content, time} schemas."""
    text = str(msg.get("text") if msg.get("text") is not None else msg.get("content", ""))
    ts_raw = msg.get("timestamp_ms")
    if ts_raw is None:
        t = msg.get("time")
        if isinstance(t, (int, float)):
            ts_ms = int(t * 1000) if t < 1e12 else int(t)
        elif isinstance(t, str) and t.strip():
            ts_ms = int(datetime.fromisoformat(t.replace("Z", "+00:00")).timestamp() * 1000)
        else:
            ts_ms = 0
    else:
        ts_ms = int(ts_raw)
    out = dict(msg)
    out["text"] = text
    out["timestamp_ms"] = ts_ms
    return out


def segment_messages(
    messages: list[dict[str, Any]],
    gap_ms: int = THIRTY_MIN_MS,
    tz_offset_hours: int = 8,
) -> list[list[dict[str, Any]]]:
    """Filter emoji/filler noise and split by local calendar day (default UTC+8) + 30-min gap."""
    tz = timezone(timedelta(hours=tz_offset_hours))
    normalized = [normalize_message(m) for m in messages]
    cleaned = [m for m in normalized if not is_noise_message(m["text"])]
    cleaned.sort(key=lambda m: m["timestamp_ms"])
    if not cleaned:
        return []

    segments: list[list[dict[str, Any]]] = []
    cur: list[dict[str, Any]] = [cleaned[0]]
    for msg in cleaned[1:]:
        prev = cur[-1]
        prev_ts = prev["timestamp_ms"]
        cur_ts = msg["timestamp_ms"]
        prev_day = datetime.fromtimestamp(prev_ts / 1000, tz=tz).date()
        cur_day = datetime.fromtimestamp(cur_ts / 1000, tz=tz).date()
        if cur_day != prev_day or (cur_ts - prev_ts) >= gap_ms:
            segments.append(cur)
            cur = [msg]
        else:
            cur.append(msg)
    if cur:
        segments.append(cur)
    return segments


def distill_segment(segment: list[dict[str, Any]], api_key: str, base_url: str, model: str) -> dict[str, Any]:
    payload = {
        "model": model,
        "max_tokens": 2048,
        "system": (
            "Extract durable family_facts, family_episodes, and family_lexicon from the WeChat segment. "
            "Return strict JSON: {\"facts\":[],\"episodes\":[],\"lexicon\":[]}. "
            "Each fact/episode must be an object with title, body_text, keywords (array), "
            "and a verbatim quote from the messages. "
            "Each lexicon item must be an object with term, pinyin_norm (lowercase no-tone pinyin, "
            "e.g. yikexin), category, and wrong_aliases (array)."
        ),
        "messages": [{"role": "user", "content": json.dumps(segment, ensure_ascii=False)}],
    }
    req = urllib.request.Request(
        base_url.rstrip("/") + "/v1/messages",
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "x-api-key": api_key,
            "anthropic-version": "2023-06-01",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=90) as resp:
        body = json.loads(resp.read().decode("utf-8"))
    text = "".join(b.get("text", "") for b in body.get("content", []) if b.get("type") == "text").strip()
    text = re.sub(r"^```(?:json)?\s*|\s*```$", "", text)
    return json.loads(text)


def _normalize_pinyin(raw: str) -> str:
    ascii_text = unicodedata.normalize("NFKD", raw).encode("ascii", "ignore").decode("ascii").lower()
    return re.sub(r"[^a-z]", "", ascii_text)


def normalize_pinyin_norm(term: str, raw: Any = None) -> str:
    """Deterministic normalized no-tone pinyin for a lexicon term.

    Prefers model-provided pinyin, then optional pypinyin, and finally a stable
    hash fallback so upload never sends an empty pinyin_norm that NAS skips.
    """
    if isinstance(raw, str):
        normalized = _normalize_pinyin(raw)
        if normalized:
            return normalized
    try:
        from pypinyin import lazy_pinyin  # type: ignore[import-not-found]

        normalized = _normalize_pinyin("".join(lazy_pinyin(term)))
        if normalized:
            return normalized
    except Exception:
        pass
    slug = re.sub(r"[^a-z0-9]", "", unicodedata.normalize("NFKD", term).encode("ascii", "ignore").decode("ascii").lower())
    if slug:
        return slug
    return "t" + hashlib.sha256(term.encode("utf-8")).hexdigest()[:16]


def _normalize_cards(raw_cards: Any, default_kind: str) -> list[dict[str, Any]]:
    if not isinstance(raw_cards, list):
        return []
    cards: list[dict[str, Any]] = []
    for raw in raw_cards:
        if not isinstance(raw, dict):
            continue
        card = dict(raw)
        card["kind"] = str(card.get("kind") or "").strip() or default_kind
        card_id = str(card.get("card_id") or "").strip()
        if not card_id:
            seed = json.dumps(card, ensure_ascii=False, sort_keys=True)
            digest = hashlib.sha256(seed.encode("utf-8")).hexdigest()[:16]
            card_id = f"wechat_{default_kind}_{digest}"
        card["card_id"] = card_id
        for list_key, json_key in (("keywords", "keywords_json"), ("evidence", "evidence_json")):
            value = card.get(json_key)
            if value is None and isinstance(card.get(list_key), list):
                card[json_key] = json.dumps(card[list_key], ensure_ascii=False)
            elif isinstance(value, (list, dict)):
                card[json_key] = json.dumps(value, ensure_ascii=False)
        if "evidence_json" not in card and isinstance(card.get("quote"), str) and card["quote"].strip():
            card["evidence_json"] = json.dumps([{"quote": card["quote"].strip()}], ensure_ascii=False)
        cards.append(card)
    return cards


def _normalize_lexicon(raw_lexicon: Any) -> list[dict[str, Any]]:
    if not isinstance(raw_lexicon, list):
        return []
    lexicon: list[dict[str, Any]] = []
    for raw in raw_lexicon:
        if not isinstance(raw, dict):
            continue
        term = str(raw.get("term") or "").strip()
        if not term:
            continue
        entry = dict(raw)
        entry["term"] = term
        raw_pinyin = entry.get("pinyin_norm") or entry.get("pinyin")
        entry["pinyin_norm"] = normalize_pinyin_norm(term, raw_pinyin)
        aliases = entry.get("wrong_aliases")
        if aliases is None:
            entry["wrong_aliases"] = "[]"
        elif not isinstance(aliases, str):
            entry["wrong_aliases"] = json.dumps(aliases, ensure_ascii=False)
        if not entry.get("category"):
            entry["category"] = "custom"
        lexicon.append(entry)
    return lexicon


def prepare_coldstart_payload(merged: dict[str, Any]) -> dict[str, Any]:
    """Fill NAS-required deterministic fields (card_id/kind/pinyin_norm) before import."""
    return {
        "cards": _normalize_cards(merged.get("facts", []), "fact")
        + _normalize_cards(merged.get("episodes", []), "episode"),
        "lexicon": _normalize_lexicon(merged.get("lexicon", [])),
    }


def upload_coldstart_to_nas(nas_url: str, token: str, merged: dict[str, Any]) -> None:
    body = prepare_coldstart_payload(merged)
    req = urllib.request.Request(
        nas_url.rstrip("/") + "/family/v1/admin/import",
        data=json.dumps(body, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=60) as resp:
        if resp.status >= 300:
            raise RuntimeError(f"NAS import failed: HTTP {resp.status}")


def main() -> None:
    parser = argparse.ArgumentParser(description="Cold-start FamilyPocket KB from WeChat 4.x exported JSON")
    parser.add_argument("--input", required=True, help="Path to exported WeChat JSON array")
    parser.add_argument("--output", required=True, help="Path to write distilled cold-start JSON")
    parser.add_argument("--base-url", default="https://api.deepseek.com/anthropic")
    parser.add_argument("--model", default="deepseek-flash")
    parser.add_argument("--tz-offset-hours", type=int, default=8, help="Local timezone offset in hours (default +8)")
    parser.add_argument("--nas-url", default=None, help="Optional NAS hub URL to import distilled KB directly")
    parser.add_argument("--token", default="", help="Device Bearer token for NAS upload")
    parser.add_argument("--dry-run", action="store_true", help="Only segment and report counts without calling API")
    args = parser.parse_args()

    messages = json.loads(Path(args.input).read_text(encoding="utf-8"))
    segments = segment_messages(messages, tz_offset_hours=args.tz_offset_hours)
    if args.dry_run:
        print(json.dumps({"input_messages": len(messages), "segments": len(segments)}, ensure_ascii=False))
        return

    api_key = os.environ.get("DEEPSEEK_API_KEY", "")
    if not api_key:
        raise SystemExit("DEEPSEEK_API_KEY environment variable is required")

    merged = {"facts": [], "episodes": [], "lexicon": []}
    for seg in segments:
        res = distill_segment(seg, api_key, args.base_url, args.model)
        for k in merged:
            merged[k].extend(res.get(k, []))

    Path(args.output).write_text(json.dumps(merged, ensure_ascii=False, indent=2), encoding="utf-8")
    if args.nas_url:
        upload_coldstart_to_nas(args.nas_url, args.token, merged)
    print(f"Wrote {len(merged['facts'])} facts, {len(merged['episodes'])} episodes, {len(merged['lexicon'])} lexicon terms")


if __name__ == "__main__":
    main()
