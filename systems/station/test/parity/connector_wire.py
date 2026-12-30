#!/usr/bin/env python3
"""Bidirectional parity & adversarial verification for Salix connector wire frames.

Orchestrates the pinned Node reference (`systems/station/src/connector/message.ts`)
and the Pion test probe (`connector_wire_probe`) across W01-W12 without adding
any JavaScript protocol logic.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import os
import platform
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

EXPECTED_MESSAGE_TS_SHA256 = (
    "5ecd5ed3396fc7bfb1339d5684f6bb94a8dbd16c29e359b8a91f74d54550578d"
)
DEFAULT_SEED = 20261228
REQUIRED_FAMILIES = tuple(f"W{i:02d}" for i in range(1, 13))
REQUIRED_FIXTURE_FAMILIES = ("W01", "W02", "W03", "W04", "W05", "W07", "W08", "W09", "W10", "W11")
ALLOWED_FIXTURE_KINDS = frozenset(
    {
        "parity_encode",
        "negative_binary",
        "decode_valid_binary",
        "malformed_divergence",
        "edge_base64_divergence",
        "relay_decode",
        "relay_encode",
        "sequence_item",
    }
)

# P1-A: Independently frozen W11 11-frame mixed sequence (never derived from input fixture).
EXPECTED_W11_SEQUENCE: tuple[dict[str, Any], ...] = (
    {
        "case_id": "W11_seq1_01_heartbeat",
        "seq_op": "decode_text",
        "expected_kind": "text",
        "expected_data_kind": "none",
        "expected_head": {"type": "heartbeat"},
    },
    {
        "case_id": "W11_seq1_02_stream_bin",
        "seq_op": "node_bin_then_pion_decode",
        "expected_kind": "stream",
        "expected_data_kind": "bytes",
        "expected_head": {"id": "seq-1", "type": "stream", "stream": {"channel": "data", "seq": 1}},
        "expected_bytes_hex": "aa55",
    },
    {
        "case_id": "W11_seq1_03_relay",
        "seq_op": "decode_relay",
        "expected_kind": "relay",
        "expected_data_kind": "bytes",
        "expected_peer_hex": "11" * 32,
        "expected_bytes_hex": "beef",
    },
    {
        "case_id": "W11_seq1_04_stream_ack",
        "seq_op": "decode_text",
        "expected_kind": "text",
        "expected_data_kind": "absent",
        "expected_head": {"id": "seq-1", "type": "stream", "stream": {"channel": "ack", "seq": 1}},
    },
    {
        "case_id": "W11_seq1_05_dup_seq_unknown_chan",
        "seq_op": "node_bin_then_pion_decode",
        "expected_kind": "stream",
        "expected_data_kind": "bytes",
        "expected_head": {"id": "seq-1", "type": "stream", "stream": {"channel": "custom_x", "seq": 1}},
        "expected_bytes_hex": "ccdd",
    },
    {
        "case_id": "W11_seq1_06_done",
        "seq_op": "decode_text",
        "expected_kind": "text",
        "expected_data_kind": "text",
        "expected_head": {
            "id": "seq-1",
            "type": "stream",
            "stream": {"channel": "done", "data": '{"ok":true}', "eof": True, "seq": 2},
        },
    },
    {
        "case_id": "W11_seq1_07_error",
        "seq_op": "decode_text",
        "expected_kind": "text",
        "expected_data_kind": "none",
        "expected_head": {"id": "seq-1", "type": "error", "error": "stream aborted"},
    },
    {
        "case_id": "W11_seq2_01_rev_seq5",
        "seq_op": "node_bin_then_pion_decode",
        "expected_kind": "stream",
        "expected_data_kind": "bytes",
        "expected_head": {"id": "rev-1", "type": "stream", "stream": {"channel": "telemetry", "seq": 5}},
        "expected_bytes_hex": "05",
    },
    {
        "case_id": "W11_seq2_02_rev_seq3",
        "seq_op": "node_bin_then_pion_decode",
        "expected_kind": "stream",
        "expected_data_kind": "bytes",
        "expected_head": {"id": "rev-1", "type": "stream", "stream": {"channel": "telemetry", "seq": 3}},
        "expected_bytes_hex": "03",
    },
    {
        "case_id": "W11_seq2_03_rev_seq3_dup",
        "seq_op": "node_bin_then_pion_decode",
        "expected_kind": "stream",
        "expected_data_kind": "bytes",
        "expected_head": {"id": "rev-1", "type": "stream", "stream": {"channel": "telemetry", "seq": 3}},
        "expected_bytes_hex": "0333",
    },
    {
        "case_id": "W11_seq2_04_rev_seq1",
        "seq_op": "node_bin_then_pion_decode",
        "expected_kind": "stream",
        "expected_data_kind": "bytes",
        "expected_head": {"id": "rev-1", "type": "stream", "stream": {"channel": "telemetry", "seq": 1}},
        "expected_bytes_hex": "01",
    },
)

# P1-C: Independently frozen W12 expected cut & flip coverage sets.
W12_VALID_HEAD = b'{"id":"fuzz","type":"stream","stream":{"channel":"data","seq":7}}'
W12_VALID_TAIL = bytes([0x00, 0xFF, 0x80, 0x42, 0x99])
W12_VALID_FRAME = bytes([2]) + struct.pack(">I", len(W12_VALID_HEAD)) + W12_VALID_HEAD + W12_VALID_TAIL
W12_EXPECTED_CUTS = frozenset(range(0, 5 + len(W12_VALID_HEAD)))  # 0..69 (70 positions)
W12_EXPECTED_FLIPS = frozenset(
    (byte_idx, mask) for byte_idx in range(1, 5) for mask in (0x01, 0x80, 0xFF)
)  # 12 flips

# P1-C: Independently frozen W03/W04/W05/W07/W08/W09/W10 minimum branch matrices.
REQUIRED_W03_MATRIX = frozenset(
    (can_bin, peer_bin, bucket)
    for can_bin in (False, True)
    for peer_bin in (False, True)
    for bucket in ("absent", "text", "empty_bytes", "nonempty_bytes")
)
REQUIRED_W09_BASE64_INPUTS = frozenset({"AP8", "A\nP8=", "A!P8=", "AB=="})
REQUIRED_W04_CANONICAL_HEX = "020000000d7b2273747265616d223a7b7d7d00ff"
REQUIRED_W04_FALLBACK_TEXT = '{"stream":{"data":"AP8="}}'

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent.parent.parent
DEFAULT_MESSAGE_TS = REPO_ROOT / "systems/station/src/connector/message.ts"
DEFAULT_NODE_VERSION_FILE = REPO_ROOT / "systems/station/.node-version"
DEFAULT_FIXTURE = SCRIPT_DIR / "fixtures/connector_wire_vectors.jsonl"

# Pure pass-through adapter: imports exports from systems/station/src/connector/message.ts
# and marshals JSONL <-> Buffer via Node stdlib only. Zero negotiation switches,
# zero u32BE frame slicing, and zero protocol logic live here.
NODE_ADAPTER_JS = r"""
import fs from "node:fs";
import { pathToFileURL } from "node:url";

const mod = await import(pathToFileURL(process.argv[1]).href);
const inputPath = process.argv[2];
const raw = fs.readFileSync(inputPath, "utf8");

function materializeMessage(c) {
  const msg = structuredClone(c.message);
  if (
    msg &&
    typeof msg === "object" &&
    !Array.isArray(msg) &&
    msg.stream &&
    typeof msg.stream === "object" &&
    !Array.isArray(msg.stream)
  ) {
    if (c.data_kind === "bytes") {
      msg.stream.data = Buffer.from(c.bytes_hex || "", "hex");
    } else if (c.data_kind === "absent") {
      delete msg.stream.data;
    }
  }
  return msg;
}

function snapshotMessage(msg) {
  return JSON.stringify(msg, (_k, v) =>
    Buffer.isBuffer(v) ? { __buf: v.toString("hex") } : v,
  );
}

const outLines = [];
for (const rawLine of raw.split("\n")) {
  const line = rawLine.endsWith("\r") ? rawLine.slice(0, -1) : rawLine;
  if (!line.trim()) continue;
  const c = JSON.parse(line);
  const id = c.case_id;
  if (c.op === "encodeMessage") {
    const msg = materializeMessage(c);
    const before = snapshotMessage(msg);
    const outObj = mod.encodeMessage(msg);
    const after = snapshotMessage(msg);
    const text = JSON.stringify(outObj);
    outLines.push(
      JSON.stringify({
        case_id: id,
        frame_hex: Buffer.from(text, "utf8").toString("hex"),
        mutated: before !== after,
      }),
    );
  } else if (c.op === "binaryStreamFrame") {
    const msg = materializeMessage(c);
    const before = snapshotMessage(msg);
    const bin = mod.binaryStreamFrame(msg);
    const after = snapshotMessage(msg);
    outLines.push(
      JSON.stringify({
        case_id: id,
        is_null: bin === null,
        frame_hex: bin ? bin.toString("hex") : "",
        mutated: before !== after,
      }),
    );
  } else if (c.op === "readBinaryStreamFrame") {
    const buf = Buffer.from(c.frame_hex || "", "hex");
    try {
      const dec = mod.readBinaryStreamFrame(buf);
      if (dec === null) {
        outLines.push(
          JSON.stringify({
            case_id: id,
            kind: "ignored",
            head_utf8_hex: "",
            bytes_hex: "",
            stream_is_array: false,
            error_class: "ignored",
          }),
        );
      } else {
        const isArr = Array.isArray(dec.stream);
        const tail = Buffer.isBuffer(dec.stream?.data)
          ? dec.stream.data
          : Buffer.alloc(0);
        const head = { ...dec };
        if (isArr) {
          head.stream = [];
        } else {
          const st = { ...dec.stream };
          delete st.data;
          head.stream = st;
        }
        outLines.push(
          JSON.stringify({
            case_id: id,
            kind: "stream",
            head_utf8_hex: Buffer.from(JSON.stringify(head), "utf8").toString("hex"),
            bytes_hex: tail.toString("hex"),
            stream_is_array: isArr,
            error_class: "",
          }),
        );
      }
    } catch (_e) {
      outLines.push(
        JSON.stringify({
          case_id: id,
          kind: "invalid_json",
          head_utf8_hex: "",
          bytes_hex: "",
          stream_is_array: false,
          error_class: "invalid_json",
        }),
      );
    }
  } else if (c.op === "streamBytes") {
    const msg = materializeMessage(c);
    const stream = msg.stream ?? {};
    const bytes = mod.streamBytes(stream);
    outLines.push(
      JSON.stringify({
        case_id: id,
        bytes_hex: bytes.toString("hex"),
      }),
    );
  } else if (c.op === "parseJson") {
    const rawText = Buffer.from(c.frame_hex || "", "hex").toString("utf8");
    try {
      const parsed = JSON.parse(rawText);
      outLines.push(
        JSON.stringify({
          case_id: id,
          kind: "text",
          head_utf8_hex: Buffer.from(JSON.stringify(parsed), "utf8").toString("hex"),
          error_class: "",
        }),
      );
    } catch (_e) {
      outLines.push(
        JSON.stringify({
          case_id: id,
          kind: "invalid_json",
          head_utf8_hex: "",
          error_class: "invalid_json",
        }),
      );
    }
  } else {
    throw new Error(`unsupported node op: ${c.op}`);
  }
}
process.stdout.write(outLines.join("\n") + (outLines.length ? "\n" : ""));
"""


def split_jsonl_lines(text: str) -> list[str]:
    """Split JSONL strictly on LF (stripping optional trailing CR), preserving U+2028/U+2029."""
    out: list[str] = []
    for raw_line in text.split("\n"):
        if raw_line.endswith("\r"):
            raw_line = raw_line[:-1]
        if raw_line.strip():
            out.append(raw_line)
    return out


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path, normalize_lf: bool = False) -> str:
    raw = path.read_bytes()
    if normalize_lf:
        raw = raw.replace(b"\r\n", b"\n")
    return sha256_bytes(raw)


def first_diff_offset(a: bytes, b: bytes) -> int:
    limit = min(len(a), len(b))
    for idx in range(limit):
        if a[idx] != b[idx]:
            return idx
    if len(a) != len(b):
        return limit
    return -1


def canonical_json_bytes(obj: Any) -> bytes:
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def first_json_diff_path(expected: Any, actual: Any, path: str = "$") -> str:
    """Return the first deterministic JSONPath where two decoded JSON values diverge."""
    if type(expected) is bool or type(actual) is bool:
        return "" if (type(expected) is type(actual) and expected == actual) else path
    if isinstance(expected, (int, float)) and isinstance(actual, (int, float)):
        return "" if expected == actual else path
    if type(expected) is not type(actual):
        return path
    if isinstance(expected, dict):
        for k in sorted(set(expected.keys()) | set(actual.keys())):
            child_path = f"{path}.{k}"
            if k not in expected or k not in actual:
                return child_path
            sub = first_json_diff_path(expected[k], actual[k], child_path)
            if sub:
                return sub
        return ""
    if isinstance(expected, list):
        limit = min(len(expected), len(actual))
        for idx in range(limit):
            sub = first_json_diff_path(expected[idx], actual[idx], f"{path}[{idx}]")
            if sub:
                return sub
        if len(expected) != len(actual):
            return f"{path}[{limit}]"
        return ""
    return "" if expected == actual else path


def json_diff_details(
    expected_obj: Any,
    actual_obj: Any,
    expected_raw: bytes | None = None,
    actual_raw: bytes | None = None,
) -> dict[str, Any]:
    """Compute accurate diff_offset with explicit coordinate basis (P2-C)."""
    diff_path = first_json_diff_path(expected_obj, actual_obj) or "$"
    if expected_raw is not None and actual_raw is not None:
        raw_off = first_diff_offset(expected_raw, actual_raw)
        if raw_off >= 0:
            return {
                "diff_offset": raw_off,
                "diff_offset_basis": "raw_frame_bytes",
                "diff_json_path": diff_path,
            }
    canon_off = first_diff_offset(canonical_json_bytes(expected_obj), canonical_json_bytes(actual_obj))
    return {
        "diff_offset": max(canon_off, 0),
        "diff_offset_basis": "canonical_json_bytes",
        "diff_json_path": diff_path,
    }


def semantic_json_equal(a: Any, b: Any) -> bool:
    """Strict semantic JSON equality: object keys unordered, arrays ordered, bool != int."""
    if type(a) is bool or type(b) is bool:
        return type(a) is type(b) and a == b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return a == b
    if type(a) is not type(b):
        return False
    if isinstance(a, dict):
        if set(a.keys()) != set(b.keys()):
            return False
        return all(semantic_json_equal(a[k], b[k]) for k in a)
    if isinstance(a, list):
        if len(a) != len(b):
            return False
        return all(semantic_json_equal(x, y) for x, y in zip(a, b))
    return a == b


def parse_binary_stream_in_python(frame_bytes: bytes) -> tuple[dict[str, Any], bytes, int]:
    """Parse a 0x02 binary stream frame in Python (keeps u32BE parsing out of JS)."""
    if len(frame_bytes) < 5 or frame_bytes[0] != 2:
        raise ValueError("not a 0x02 binary stream frame")
    head_len = struct.unpack(">I", frame_bytes[1:5])[0]
    if 5 + head_len > len(frame_bytes):
        raise ValueError(f"truncated binary stream frame: declared {head_len}, remaining {len(frame_bytes) - 5}")
    head_obj = json.loads(frame_bytes[5 : 5 + head_len].decode("utf-8"))
    tail = frame_bytes[5 + head_len :]
    return head_obj, tail, head_len


def run_node_batch(node_bin: str, message_ts: Path, cases: list[dict[str, Any]]) -> list[dict[str, Any]]:
    if not cases:
        return []
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", suffix=".jsonl", delete=False) as tf:
        in_path = Path(tf.name)
        for item in cases:
            tf.write(json.dumps(item, ensure_ascii=True) + "\n")
    try:
        proc = subprocess.run(
            [node_bin, "--input-type=module", "-e", NODE_ADAPTER_JS, str(message_ts), str(in_path)],
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        if proc.returncode != 0:
            raise RuntimeError(
                f"node reference failed (rc={proc.returncode}): {proc.stderr.strip()}"
            )
        return [json.loads(line) for line in split_jsonl_lines(proc.stdout)]
    finally:
        try:
            in_path.unlink()
        except OSError:
            pass


def run_pion_batch(probe_bin: Path, cases: list[dict[str, Any]]) -> list[dict[str, Any]]:
    if not cases:
        return []
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", suffix=".jsonl", delete=False) as tf:
        in_path = Path(tf.name)
        for item in cases:
            tf.write(json.dumps(item, ensure_ascii=True) + "\n")
    try:
        proc = subprocess.run(
            [str(probe_bin), "--input", str(in_path)],
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        if proc.returncode != 0:
            raise RuntimeError(
                f"pion probe failed (rc={proc.returncode}): {proc.stderr.strip()}"
            )
        return [json.loads(line) for line in split_jsonl_lines(proc.stdout)]
    finally:
        try:
            in_path.unlink()
        except OSError:
            pass


def node_encode_outgoing_batch(
    node_bin: str,
    message_ts: Path,
    cases: list[dict[str, Any]],
) -> tuple[list[dict[str, Any]], int]:
    """Orchestrate outgoing encoding in Python using pure message.ts exports."""
    calls = 0
    bin_req: list[dict[str, Any]] = []
    txt_req: list[dict[str, Any]] = []
    for c in cases:
        payload = {
            "case_id": c["case_id"],
            "message": c["message"],
            "data_kind": c["data_kind"],
            "bytes_hex": c["bytes_hex"],
        }
        if c["can_send_binary"] and c["peer_binary_streams"]:
            bin_req.append({**payload, "op": "binaryStreamFrame"})
        else:
            txt_req.append({**payload, "op": "encodeMessage"})

    bin_res = run_node_batch(node_bin, message_ts, bin_req)
    calls += len(bin_req)
    bin_by_id = {r["case_id"]: r for r in bin_res}

    # For cases where binaryStreamFrame returned null, fall back to encodeMessage
    fallback_req: list[dict[str, Any]] = []
    for req in bin_req:
        r = bin_by_id.get(req["case_id"])
        if r is not None and r["is_null"]:
            fallback_req.append({**req, "op": "encodeMessage"})

    all_txt_req = txt_req + fallback_req
    txt_res = run_node_batch(node_bin, message_ts, all_txt_req)
    calls += len(all_txt_req)
    txt_by_id = {r["case_id"]: r for r in txt_res}

    out: list[dict[str, Any]] = []
    for c in cases:
        cid = c["case_id"]
        br = bin_by_id.get(cid)
        if br is not None and not br["is_null"]:
            frame_bytes = bytes.fromhex(br["frame_hex"])
            head_obj, tail, _hlen = parse_binary_stream_in_python(frame_bytes)
            out.append(
                {
                    "case_id": cid,
                    "kind": "binary",
                    "data_kind": "bytes",
                    "head": head_obj,
                    "frame_hex": br["frame_hex"],
                    "bytes_hex": tail.hex(),
                    "mutated": br["mutated"],
                    "error_class": "",
                }
            )
        else:
            tr = txt_by_id[cid]
            text_bytes = bytes.fromhex(tr["frame_hex"])
            head_obj = json.loads(text_bytes.decode("utf-8"))
            out.append(
                {
                    "case_id": cid,
                    "kind": "text",
                    "data_kind": c["data_kind"],
                    "head": head_obj,
                    "frame_hex": tr["frame_hex"],
                    "bytes_hex": "",
                    "mutated": tr["mutated"] or (br["mutated"] if br else False),
                    "error_class": "",
                }
            )
    return out, calls


def index_results_strict(
    expected_ids: list[str],
    results: list[dict[str, Any]],
    source_name: str,
) -> tuple[dict[str, dict[str, Any]], list[dict[str, Any]]]:
    failures: list[dict[str, Any]] = []
    by_id: dict[str, dict[str, Any]] = {}
    seen_order: list[str] = []
    for row in results:
        cid = row.get("case_id")
        if not isinstance(cid, str) or not cid:
            failures.append(
                {
                    "case_id": "<missing>",
                    "source": source_name,
                    "reason": "missing_or_empty_case_id",
                    "diff_offset": 0,
                }
            )
            continue
        if cid in by_id:
            failures.append(
                {
                    "case_id": cid,
                    "source": source_name,
                    "reason": "duplicate_case_id",
                    "diff_offset": 0,
                }
            )
            continue
        by_id[cid] = row
        seen_order.append(cid)

    expected_set = set(expected_ids)
    for cid in expected_ids:
        if cid not in by_id:
            failures.append(
                {
                    "case_id": cid,
                    "source": source_name,
                    "reason": "missing_case_id",
                    "diff_offset": 0,
                }
            )
    for cid in seen_order:
        if cid not in expected_set:
            failures.append(
                {
                    "case_id": cid,
                    "source": source_name,
                    "reason": "unexpected_case_id",
                    "diff_offset": 0,
                }
            )
    if not failures and seen_order != expected_ids:
        for idx, (exp, got) in enumerate(zip(expected_ids, seen_order)):
            if exp != got:
                failures.append(
                    {
                        "case_id": exp,
                        "source": source_name,
                        "reason": f"case_order_mismatch: got {got} at index {idx}",
                        "diff_offset": idx,
                    }
                )
                break
    return by_id, failures


def compare_encode_results(
    cases: list[dict[str, Any]],
    node_rows: list[dict[str, Any]],
    pion_rows: list[dict[str, Any]],
) -> tuple[set[str], list[dict[str, Any]], list[dict[str, Any]]]:
    """Compare per-case encode results; returns (passed_case_ids, batch_structural_failures, per_case_failures)."""
    expected_ids = [c["case_id"] for c in cases]
    node_map, f_node = index_results_strict(expected_ids, node_rows, "node")
    pion_map, f_pion = index_results_strict(expected_ids, pion_rows, "pion")
    batch_failures = f_node + f_pion
    per_case_failures: list[dict[str, Any]] = []
    passed_ids: set[str] = set()

    for c in cases:
        cid = c["case_id"]
        nr = node_map.get(cid)
        pr = pion_map.get(cid)
        if nr is None or pr is None:
            continue

        if nr.get("mutated"):
            per_case_failures.append(
                {"case_id": cid, "reason": "node_mutated_input_object", "diff_offset": 0, "input": c}
            )
            continue
        if pr.get("error_class", "") != "":
            per_case_failures.append(
                {
                    "case_id": cid,
                    "reason": f"pion_unexpected_error_class: {pr.get('error_class')}",
                    "diff_offset": 0,
                    "input": c,
                }
            )
            continue
        if nr["kind"] != pr["kind"]:
            per_case_failures.append(
                {
                    "case_id": cid,
                    "reason": f"kind_mismatch: node={nr['kind']} pion={pr['kind']}",
                    "diff_offset": 0,
                    "input": c,
                    "node": nr,
                    "pion": pr,
                }
            )
            continue
        if not semantic_json_equal(nr["head"], pr["head"]):
            nb_raw = bytes.fromhex(nr["frame_hex"]) if nr.get("frame_hex") else None
            pb_raw = bytes.fromhex(pr["frame_hex"]) if pr.get("frame_hex") else None
            diff_info = json_diff_details(nr["head"], pr["head"], nb_raw, pb_raw)
            per_case_failures.append(
                {
                    "case_id": cid,
                    "reason": "head_json_mismatch",
                    **diff_info,
                    "input": c,
                    "node_head": nr["head"],
                    "pion_head": pr["head"],
                }
            )
            continue

        if nr["kind"] == "binary":
            if pr.get("data_kind") != "bytes":
                per_case_failures.append(
                    {
                        "case_id": cid,
                        "reason": f"binary_data_kind_mismatch: expected=bytes got={pr.get('data_kind')}",
                        "diff_offset": 0,
                        "input": c,
                    }
                )
                continue
            nb = bytes.fromhex(nr["frame_hex"])
            pb = bytes.fromhex(pr["frame_hex"])
            if len(nb) < 5 or len(pb) < 5 or nb[0] != 2 or pb[0] != 2:
                per_case_failures.append(
                    {"case_id": cid, "reason": "invalid_binary_prefix", "diff_offset": 0, "diff_offset_basis": "raw_frame_bytes", "input": c}
                )
                continue
            n_hlen = struct.unpack(">I", nb[1:5])[0]
            p_hlen = struct.unpack(">I", pb[1:5])[0]
            if n_hlen != p_hlen:
                per_case_failures.append(
                    {
                        "case_id": cid,
                        "reason": f"header_length_mismatch: node={n_hlen} pion={p_hlen}",
                        "diff_offset": first_diff_offset(nb, pb),
                        "diff_offset_basis": "raw_frame_bytes",
                        "input": c,
                        "node_head_utf8": nb[5 : 5 + n_hlen].decode("utf-8", errors="replace"),
                        "pion_head_utf8": pb[5 : 5 + p_hlen].decode("utf-8", errors="replace"),
                    }
                )
                continue
            n_tail = nb[5 + n_hlen :]
            p_tail = pb[5 + p_hlen :]
            if n_tail != p_tail:
                tail_off = first_diff_offset(n_tail, p_tail)
                per_case_failures.append(
                    {
                        "case_id": cid,
                        "reason": "binary_tail_bytes_mismatch",
                        "diff_offset": 5 + p_hlen + tail_off,
                        "diff_offset_basis": "raw_frame_bytes",
                        "input": c,
                    }
                )
                continue
            if "exact_frame_hex" in c:
                exp_bytes = bytes.fromhex(c["exact_frame_hex"])
                mismatch = False
                for side, actual in (("node", nb), ("pion", pb)):
                    if actual != exp_bytes:
                        per_case_failures.append(
                            {
                                "case_id": cid,
                                "reason": f"{side}_exact_frame_hex_mismatch",
                                "diff_offset": first_diff_offset(exp_bytes, actual),
                                "diff_offset_basis": "raw_frame_bytes",
                                "input": c,
                            }
                        )
                        mismatch = True
                        break
                if mismatch:
                    continue
            if "exact_head_len" in c and (n_hlen != c["exact_head_len"] or p_hlen != c["exact_head_len"]):
                per_case_failures.append(
                    {
                        "case_id": cid,
                        "reason": f"exact_head_len_mismatch: expected={c['exact_head_len']} node={n_hlen} pion={p_hlen}",
                        "diff_offset": 1,
                        "diff_offset_basis": "raw_frame_bytes",
                        "input": c,
                    }
                )
                continue
        else:
            nb = bytes.fromhex(nr["frame_hex"])
            pb = bytes.fromhex(pr["frame_hex"])
            if "exact_text" in c:
                exp_bytes = c["exact_text"].encode("utf-8")
                mismatch = False
                for side, actual in (("node", nb), ("pion", pb)):
                    if actual != exp_bytes:
                        per_case_failures.append(
                            {
                                "case_id": cid,
                                "reason": f"{side}_exact_text_mismatch",
                                "diff_offset": first_diff_offset(exp_bytes, actual),
                                "diff_offset_basis": "raw_frame_bytes",
                                "input": c,
                            }
                        )
                        mismatch = True
                        break
                if mismatch:
                    continue
        passed_ids.add(cid)

    return passed_ids, batch_failures, per_case_failures


def build_w06_cases(rng: random.Random) -> list[dict[str, Any]]:
    cases: list[dict[str, Any]] = []
    for size in (0, 1, 2, 3, 32767, 32768, 32769, 65536, 262144):
        payload = bytes(rng.getrandbits(8) for _ in range(size))
        hex_payload = payload.hex()
        cases.append(
            {
                "case_id": f"W06_payload_{size}_bin",
                "family": "W06",
                "kind": "parity_encode",
                "message": {"id": f"p-{size}", "type": "stream", "stream": {"channel": "data", "seq": size + 1}},
                "data_kind": "bytes",
                "bytes_hex": hex_payload,
                "can_send_binary": True,
                "peer_binary_streams": True,
            }
        )
        cases.append(
            {
                "case_id": f"W06_payload_{size}_b64",
                "family": "W06",
                "kind": "parity_encode",
                "message": {"id": f"p-{size}", "type": "stream", "stream": {"channel": "data", "seq": size + 1}},
                "data_kind": "bytes",
                "bytes_hex": hex_payload,
                "can_send_binary": True,
                "peer_binary_streams": False,
            }
        )

    for target_len in (255, 256, 65535, 65536):
        base_msg = {"id": f"h-{target_len}", "pad": "", "stream": {"channel": "data", "seq": 1}}
        base_len = len(json.dumps(base_msg, separators=(",", ":")).encode("utf-8"))
        pad_len = target_len - base_len
        assert pad_len > 0
        msg = {"id": f"h-{target_len}", "pad": "x" * pad_len, "stream": {"channel": "data", "seq": 1}}
        actual_len = len(json.dumps(msg, separators=(",", ":")).encode("utf-8"))
        assert actual_len == target_len
        cases.append(
            {
                "case_id": f"W06_headlen_{target_len}",
                "family": "W06",
                "kind": "parity_encode",
                "message": msg,
                "data_kind": "bytes",
                "bytes_hex": "00ff42",
                "can_send_binary": True,
                "peer_binary_streams": True,
                "exact_head_len": target_len,
            }
        )

    big_relay_payload = bytes(rng.getrandbits(8) for _ in range(131072))
    big_peer = "01" * 32
    cases.append(
        {
            "case_id": "W10_relay_over_128kib",
            "family": "W10",
            "kind": "relay_encode",
            "peer_hex": big_peer,
            "bytes_hex": big_relay_payload.hex(),
            "expected_kind": "binary",
            "expected_frame_hex": ("01" + big_peer + big_relay_payload.hex()),
        }
    )
    return cases


def build_w12_ordered_batch() -> tuple[list[dict[str, Any]], dict[str, Any]]:
    """P1-5: ALL 70 prefix/header truncation cuts + 12 length-byte flips + 1 strict trailing sentinel."""
    valid_head = W12_VALID_HEAD
    valid_tail = W12_VALID_TAIL
    valid_frame = W12_VALID_FRAME
    prefix_plus_head = 5 + len(valid_head)  # 70 bytes

    cases: list[dict[str, Any]] = []
    for cut in range(0, prefix_plus_head):
        cases.append(
            {
                "case_id": f"W12_trunc_{cut:02d}",
                "family": "W12",
                "kind": "fuzz_binary",
                "w12_role": "truncation",
                "cut_len": cut,
                "frame_hex": valid_frame[:cut].hex(),
            }
        )
    for byte_idx in range(1, 5):
        for mask in (0x01, 0x80, 0xFF):
            mut = bytearray(valid_frame)
            mut[byte_idx] ^= mask
            cases.append(
                {
                    "case_id": f"W12_flip_len_b{byte_idx}_m{mask:02x}",
                    "family": "W12",
                    "kind": "fuzz_binary",
                    "w12_role": "length_flip",
                    "byte_idx": byte_idx,
                    "mask": mask,
                    "frame_hex": bytes(mut).hex(),
                }
            )
    sentinel = {
        "case_id": "W12_post_fuzz_sentinel",
        "family": "W12",
        "kind": "w12_trailing_sentinel",
        "w12_role": "trailing_sentinel",
        "frame_hex": valid_frame.hex(),
        "expected_head": json.loads(valid_head.decode("utf-8")),
        "expected_bytes_hex": valid_tail.hex(),
    }
    cases.append(sentinel)
    return cases, sentinel


def validate_fixture_minimum_matrix(raw_vectors: list[dict[str, Any]]) -> None:
    """Enforce independently frozen minimum coverage across W03-W11 (P1-A & P1-C)."""
    # W03: full 2x2x4 switch/data matrix + reconnect True->False pair
    w03_encode = [v for v in raw_vectors if v["family"] == "W03" and v["kind"] == "parity_encode"]
    seen_w03: set[tuple[bool, bool, str]] = set()
    w03_by_msg_id: dict[str, set[tuple[bool, bool]]] = {}
    for c in w03_encode:
        dk = c.get("data_kind")
        if dk == "bytes":
            bucket = "empty_bytes" if not c.get("bytes_hex") else "nonempty_bytes"
        elif dk in ("absent", "text"):
            bucket = dk
        else:
            continue
        can_bin = bool(c.get("can_send_binary"))
        peer_bin = bool(c.get("peer_binary_streams"))
        seen_w03.add((can_bin, peer_bin, bucket))
        if dk == "bytes":
            msg_id = c.get("message", {}).get("id")
            if isinstance(msg_id, str) and msg_id:
                w03_by_msg_id.setdefault(msg_id, set()).add((can_bin, peer_bin))
    missing_w03 = sorted(REQUIRED_W03_MATRIX - seen_w03)
    if missing_w03:
        raise RuntimeError(f"fixture W03 missing required negotiation matrix cells: {missing_w03}")
    has_reconnect_pair = any(
        (True, True) in states and (True, False) in states
        for states in w03_by_msg_id.values()
    )
    if not has_reconnect_pair:
        raise RuntimeError("fixture W03 missing reconnect True->False stream pair sharing message id")

    # W04: canonical binary & fallback text vectors
    w04_encode = [v for v in raw_vectors if v["family"] == "W04" and v["kind"] == "parity_encode"]
    if not any(c.get("exact_frame_hex") == REQUIRED_W04_CANONICAL_HEX for c in w04_encode):
        raise RuntimeError("fixture W04 missing canonical binary vector W04_canonical_binary")
    if not any(c.get("exact_text") == REQUIRED_W04_FALLBACK_TEXT for c in w04_encode):
        raise RuntimeError("fixture W04 missing canonical fallback text vector")

    # W05: 75B UTF-8 header + ECMA-262 number header lengths
    w05_encode = [v for v in raw_vectors if v["family"] == "W05" and v["kind"] == "parity_encode"]
    w05_head_lens = {c.get("exact_head_len") for c in w05_encode if "exact_head_len" in c}
    required_w05_lens = {75, 30, 33, 34, 37, 50}
    if not required_w05_lens.issubset(w05_head_lens):
        raise RuntimeError(
            f"fixture W05 missing required exact_head_len cases: {sorted(required_w05_lens - w05_head_lens)}"
        )

    # W07: short frames, bounds overflow, 0x80000000, 0xffffffff, unknown frame types
    w07_neg = [v for v in raw_vectors if v["family"] == "W07" and v["kind"] == "negative_binary"]
    w07_hexes = {c.get("frame_hex", "").lower() for c in w07_neg}
    if not any(len(h) == 0 for h in w07_hexes) or not any(h.startswith("0280000000") for h in w07_hexes) or not any(h.startswith("02ffffffff") for h in w07_hexes):
        raise RuntimeError("fixture W07 missing mandatory short/0x80000000/0xffffffff negative vectors")

    # W08: invalid_json + ignored + trailing valid recovery sentinel strictly after W08 negatives
    w08_items = [(idx, v) for idx, v in enumerate(raw_vectors) if v["family"] == "W08"]
    w08_neg = [(idx, v) for idx, v in w08_items if v["kind"] == "negative_binary"]
    w08_valid = [(idx, v) for idx, v in w08_items if v["kind"] == "decode_valid_binary"]
    w08_neg_kinds = {v.get("expected_kind") for _, v in w08_neg}
    w08_neg_hexes = {v.get("frame_hex", "").lower() for _, v in w08_neg}
    if "invalid_json" not in w08_neg_kinds or "ignored" not in w08_neg_kinds:
        raise RuntimeError("fixture W08 missing invalid_json or ignored negative cases")
    if "0200000000" not in w08_neg_hexes or "0200000001ff" not in w08_neg_hexes or not any("efbbbf" in h for h in w08_neg_hexes):
        raise RuntimeError("fixture W08 missing mandatory head_len=0 / bare 0xFF / UTF-8 BOM negative cases")
    last_w08_neg_idx = max(idx for idx, _ in w08_neg)
    if not any(idx > last_w08_neg_idx for idx, _ in w08_valid):
        raise RuntimeError("fixture W08 missing trailing decode_valid_binary recovery sentinel after W08 negatives")

    # W09: valid cases (stale data empty/nonempty, explicit falsy, seq 1.5+ext, seq 1e20, dup keys, trailing ws)
    # + ALL mandatory malformed & base64 divergence subclasses
    w09_valid = [v for v in raw_vectors if v["family"] == "W09" and v["kind"] == "decode_valid_binary"]
    has_stale_empty = False
    has_stale_nonempty = False
    has_explicit_falsy = False
    has_seq_frac_ext = False
    has_seq_1e20 = False
    has_dup_keys = False
    has_trailing_ws = False
    for c in w09_valid:
        raw_b = bytes.fromhex(c.get("frame_hex", ""))
        hlen = struct.unpack(">I", raw_b[1:5])[0] if len(raw_b) >= 5 else 0
        head_bytes = raw_b[5 : 5 + hlen]
        exp_h = c.get("expected_head", {})
        exp_st = exp_h.get("stream", {}) if isinstance(exp_h, dict) else {}
        if b'"data":"OLD"' in head_bytes:
            if c.get("expected_bytes_hex") == "":
                has_stale_empty = True
            else:
                has_stale_nonempty = True
        if (
            exp_st.get("eof") is False
            and exp_st.get("seq") == 0
            and type(exp_st.get("seq")) is not bool
            and exp_st.get("channel") == ""
        ):
            has_explicit_falsy = True
        if exp_st.get("seq") == 1.5 and any(k not in ("channel", "data", "eof", "seq") for k in exp_st):
            has_seq_frac_ext = True
        if exp_st.get("seq") == 1e20:
            has_seq_1e20 = True
        if head_bytes.count(b'"id"') >= 2 or head_bytes.count(b'"seq"') >= 2:
            has_dup_keys = True
        if head_bytes.endswith((b" ", b"\t", b"\r", b"\n")):
            has_trailing_ws = True
    missing_w09_valid = [
        name
        for name, present in (
            ("stale_data_empty_tail", has_stale_empty),
            ("stale_data_nonempty_tail", has_stale_nonempty),
            ("explicit_falsy_stream", has_explicit_falsy),
            ("seq_1_5_and_extension", has_seq_frac_ext),
            ("seq_1e20", has_seq_1e20),
            ("dup_keys", has_dup_keys),
            ("trailing_ws", has_trailing_ws),
        )
        if not present
    ]
    if missing_w09_valid:
        raise RuntimeError(f"fixture W09 missing mandatory valid binary decode cases: {', '.join(missing_w09_valid)}")

    w09_div = [v for v in raw_vectors if v["family"] == "W09" and v["kind"] == "malformed_divergence"]
    arr_cases = [c for c in w09_div if c.get("subkind") == "binary_array_stream"]
    if len(arr_cases) < 2 or not any(c.get("expected_tail_hex") == "" for c in arr_cases) or not any(c.get("expected_tail_hex") != "" for c in arr_cases):
        raise RuntimeError("fixture W09 missing mandatory binary_array_stream (empty + non-empty tail) cases")
    utf8_cases = [c for c in w09_div if c.get("subkind") == "binary_invalid_utf8_in_string"]
    utf8_hexes = [c.get("frame_hex", "").lower() for c in utf8_cases]
    if not any("22ffc0af22" in h for h in utf8_hexes) or not any("22ff22" in h for h in utf8_hexes):
        raise RuntimeError("fixture W09 missing mandatory invalid UTF-8 string cases (0xFFC0AF and bare 0xFF)")
    if not any(c.get("subkind") == "binary_lone_surrogate" for c in w09_div):
        raise RuntimeError("fixture W09 missing mandatory binary_lone_surrogate case")
    if not any(c.get("subkind") == "binary_i64_precision" and c.get("expected_pion_seq") == 9007199254740993 for c in w09_div):
        raise RuntimeError("fixture W09 missing mandatory binary_i64_precision (9007199254740993) case")

    w09_b64 = [v for v in raw_vectors if v["family"] == "W09" and v["kind"] == "edge_base64_divergence"]
    seen_b64 = {c.get("data_text") for c in w09_b64}
    missing_b64 = sorted(REQUIRED_W09_BASE64_INPUTS - seen_b64)
    if missing_b64:
        raise RuntimeError(f"fixture W09 missing mandatory edge_base64_divergence inputs: {missing_b64}")

    # W10: relay decode 1/32/33/34+ and relay encode 31/32/33
    w10_dec = [v for v in raw_vectors if v["family"] == "W10" and v["kind"] == "relay_decode"]
    w10_enc = [v for v in raw_vectors if v["family"] == "W10" and v["kind"] == "relay_encode"]
    w10_dec_lens = {len(bytes.fromhex(c.get("frame_hex", ""))) for c in w10_dec if c.get("frame_hex", "").lower().startswith("01")}
    if not {1, 32, 33}.issubset(w10_dec_lens) or not any(n >= 34 for n in w10_dec_lens):
        raise RuntimeError("fixture W10 missing mandatory relay decode lengths (1, 32, 33, >=34)")
    w10_enc_peer_lens = {len(bytes.fromhex(c.get("peer_hex", ""))) for c in w10_enc}
    if not {31, 32, 33}.issubset(w10_enc_peer_lens):
        raise RuntimeError("fixture W10 missing mandatory relay encode peer lengths (31, 32, 33)")

    # W11 (P1-A): validate exact frozen 11-frame sequence order, op, data_kind, and expected payloads
    w11_items = [v for v in raw_vectors if v["kind"] == "sequence_item"]
    if len(w11_items) < len(EXPECTED_W11_SEQUENCE):
        raise RuntimeError(
            f"fixture W11 ordered sequence must have >= {len(EXPECTED_W11_SEQUENCE)} items, got {len(w11_items)}"
        )
    for idx, spec in enumerate(EXPECTED_W11_SEQUENCE):
        item = w11_items[idx]
        if item.get("family") != "W11":
            raise RuntimeError(f"fixture W11 sequence item {idx} has wrong family: {item.get('family')}")
        if item.get("case_id") != spec["case_id"] or item.get("seq_op") != spec["seq_op"]:
            raise RuntimeError(
                f"fixture W11 frozen sequence violation at index {idx}: "
                f"expected ({spec['case_id']}, {spec['seq_op']}), "
                f"got ({item.get('case_id')}, {item.get('seq_op')})"
            )
        if item.get("expected_data_kind") != spec["expected_data_kind"]:
            raise RuntimeError(
                f"fixture W11 frozen sequence data_kind violation at index {idx} ({spec['case_id']}): "
                f"expected {spec['expected_data_kind']}, got {item.get('expected_data_kind')}"
            )
        if "expected_head" in spec and not semantic_json_equal(item.get("expected_head"), spec["expected_head"]):
            raise RuntimeError(
                f"fixture W11 frozen sequence head violation at index {idx} ({spec['case_id']})"
            )
        if "expected_peer_hex" in spec and item.get("expected_peer_hex") != spec["expected_peer_hex"]:
            raise RuntimeError(
                f"fixture W11 frozen sequence relay peer violation at index {idx} ({spec['case_id']})"
            )
        if "expected_bytes_hex" in spec:
            item_bytes = item.get("expected_bytes_hex") if spec["seq_op"] == "decode_relay" else item.get("bytes_hex")
            if item_bytes != spec["expected_bytes_hex"]:
                raise RuntimeError(
                    f"fixture W11 frozen sequence bytes violation at index {idx} ({spec['case_id']})"
                )


def run_fault_injection_self_checks(
    sample_cases: list[dict[str, Any]],
    sample_node_rows: list[dict[str, Any]],
    sample_pion_rows: list[dict[str, Any]],
) -> tuple[bool, list[dict[str, Any]]]:
    checks: list[dict[str, Any]] = []
    target_idx = next(
        i for i, c in enumerate(sample_cases) if c["case_id"] == "W04_canonical_binary"
    )
    target_id = sample_cases[target_idx]["case_id"]

    # 1. Flip 1 byte in frame_hex (last byte of W04 frame: offset 19)
    mut_pion_1 = copy.deepcopy(sample_pion_rows)
    orig_bytes = bytearray(bytes.fromhex(mut_pion_1[target_idx]["frame_hex"]))
    flip_off = len(orig_bytes) - 1
    orig_bytes[flip_off] ^= 0x01
    mut_pion_1[target_idx]["frame_hex"] = bytes(orig_bytes).hex()
    _, bf1, cf1 = compare_encode_results(sample_cases, sample_node_rows, mut_pion_1)
    f1 = bf1 + cf1
    ok1 = (
        len(f1) > 0
        and f1[0]["case_id"] == target_id
        and f1[0]["diff_offset"] == flip_off
    )
    checks.append(
        {
            "fault": "byte_flip",
            "detected": ok1,
            "case_id": f1[0]["case_id"] if f1 else None,
            "diff_offset": f1[0]["diff_offset"] if f1 else None,
            "reason": f1[0]["reason"] if f1 else "undetected",
        }
    )

    # 2. Drop one case_id
    mut_pion_2 = [r for i, r in enumerate(sample_pion_rows) if i != target_idx]
    _, bf2, cf2 = compare_encode_results(sample_cases, sample_node_rows, mut_pion_2)
    f2 = bf2 + cf2
    ok2 = len(f2) > 0 and f2[0]["case_id"] == target_id and f2[0]["reason"] == "missing_case_id"
    checks.append(
        {
            "fault": "missing_case_id",
            "detected": ok2,
            "case_id": f2[0]["case_id"] if f2 else None,
            "diff_offset": f2[0]["diff_offset"] if f2 else None,
            "reason": f2[0]["reason"] if f2 else "undetected",
        }
    )

    # 3. Change frame kind (binary -> text)
    mut_pion_3 = copy.deepcopy(sample_pion_rows)
    mut_pion_3[target_idx]["kind"] = "text"
    _, bf3, cf3 = compare_encode_results(sample_cases, sample_node_rows, mut_pion_3)
    f3 = bf3 + cf3
    ok3 = len(f3) > 0 and f3[0]["case_id"] == target_id and "kind_mismatch" in f3[0]["reason"]
    checks.append(
        {
            "fault": "wrong_kind",
            "detected": ok3,
            "case_id": f3[0]["case_id"] if f3 else None,
            "diff_offset": f3[0]["diff_offset"] if f3 else None,
            "reason": f3[0]["reason"] if f3 else "undetected",
        }
    )

    return all(c["detected"] for c in checks), checks


def check_repo_invariants(host_bin: Path | None) -> dict[str, Any]:
    """Verify Wave S1 non-regression invariants: default engine, host --version, probe excluded from release."""
    pion_toml = (REPO_ROOT / "systems/station/pion/pion.toml").read_text(encoding="utf-8")
    m_def = re.search(r"default-members\s*=\s*\[([^\]]*)\]", pion_toml)
    default_members = m_def.group(1) if m_def else ""
    probe_in_default = "connector_wire_probe" in default_members

    bundle_sh = (REPO_ROOT / "systems/station/scripts/bundle.sh").read_text(encoding="utf-8")
    probe_in_bundle = "connector_wire_probe" in bundle_sh

    engine_path = REPO_ROOT / "systems/station/native/launcher/src/engine.rs"
    bundle_path = REPO_ROOT / "systems/station/scripts/bundle.sh"
    engine_rs = engine_path.read_text(encoding="utf-8")
    # Keep the report key. Node remains the default outside Windows desktop staging.
    default_engine_node = (
        'default_pion_for_channel(cfg!(windows), std::env::var("COMMA_DESKTOP_CHANNEL").ok().as_deref())' in engine_rs
        and 'windows && channel.is_some_and(|s| s.trim().eq_ignore_ascii_case("staging"))' in engine_rs
        and "Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(default_pion)" in engine_rs
        and "None => return Ok(default_pion)" in engine_rs
        and '"node" => Ok(false)' in engine_rs
    )

    host_version_line = ""
    if host_bin and host_bin.is_file():
        host_version_line = subprocess.check_output([str(host_bin), "--version"], text=True, encoding="utf-8").strip()

    return {
        "default_engine_is_node": default_engine_node,
        "engine_rs_sha256": sha256_file(engine_path, normalize_lf=True),
        "bundle_sh_sha256": sha256_file(bundle_path, normalize_lf=True),
        "probe_in_default_members": probe_in_default,
        "probe_in_bundle_script": probe_in_bundle,
        "host_version_line": host_version_line,
    }


def write_outputs(
    report_path_str: str,
    failure_dir_str: str,
    report: dict[str, Any],
    failures: list[dict[str, Any]],
) -> None:
    if report_path_str:
        report_path = Path(report_path_str)
        report_path.parent.mkdir(parents=True, exist_ok=True)
        report_path.write_text(
            json.dumps(report, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
    if failures and failure_dir_str:
        fdir = Path(failure_dir_str)
        fdir.mkdir(parents=True, exist_ok=True)
        (fdir / "minimal-failure.json").write_text(
            json.dumps(failures[0], indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )


def finalize_existing_report(args: argparse.Namespace) -> int:
    """Attach post-parity launcher & invariant verification results to an existing report."""
    rpath = Path(args.finalize_report)
    if not rpath.is_file():
        print(f"error: cannot finalize missing report: {rpath}", file=sys.stderr)
        return 2
    report = json.loads(rpath.read_text(encoding="utf-8"))
    host_bin = Path(args.host_bin).resolve() if args.host_bin else None
    inv = check_repo_invariants(host_bin)
    tests_list = [t.strip() for t in args.launcher_tests.split(",") if t.strip()]
    required_tests = [t.strip() for t in args.require_launcher_tests.split(",") if t.strip()]
    missing_launcher_tests = [t for t in required_tests if t not in tests_list]
    launcher_passed = (
        args.launcher_status == "ok"
        and len(tests_list) > 0
        and len(missing_launcher_tests) == 0
    )
    report["launcher"] = {
        "executed": True,
        "passed": launcher_passed,
        "tests": tests_list,
        "required_tests": required_tests,
        "missing_required_tests": missing_launcher_tests,
    }
    report["invariants"] = inv

    counts = report.get("counts", {})
    total_cases = counts.get("total_cases", 0)
    passed = counts.get("passed", 0)
    failed = counts.get("failed", -1)
    known_malformed = counts.get("known_malformed_divergences", 0)
    skipped = counts.get("skipped", -1)
    balanced = total_cases == (passed + failed + known_malformed + skipped)
    failures_list = report.get("failures")
    mut = report.get("mutation_checks", {})
    cross = report.get("cross_decode_counts", {})
    cross_ok = (
        cross.get("node_to_pion", {}).get("text", 0) > 0
        and cross.get("node_to_pion", {}).get("binary", 0) > 0
        and cross.get("pion_to_node", {}).get("text", 0) > 0
        and cross.get("pion_to_node", {}).get("binary", 0) > 0
    )

    reasons: list[str] = []
    if not isinstance(failures_list, list) or len(failures_list) != 0:
        reasons.append(f"report contains {len(failures_list) if isinstance(failures_list, list) else 'invalid'} failures")
    if failed != 0:
        reasons.append(f"counts.failed={failed} != 0")
    if skipped != 0:
        reasons.append(f"counts.skipped={skipped} != 0")
    if total_cases <= 0:
        reasons.append(f"counts.total_cases={total_cases} <= 0")
    if not balanced:
        reasons.append("counts accounting unbalanced")
    if mut.get("executed") is not True or mut.get("passed") is not True:
        reasons.append(f"mutation_checks not passed (executed={mut.get('executed')}, passed={mut.get('passed')})")
    if not cross_ok:
        reasons.append(f"incomplete cross_decode_counts: {cross}")
    if args.launcher_status != "ok":
        reasons.append(f"launcher_status={args.launcher_status}")
    if len(tests_list) == 0:
        reasons.append("empty --launcher-tests")
    if missing_launcher_tests:
        reasons.append(f"missing required launcher tests: {','.join(missing_launcher_tests)}")
    if not inv["default_engine_is_node"]:
        reasons.append("default_engine_is_node=false")
    if inv["probe_in_default_members"]:
        reasons.append("probe_in_default_members=true")
    if inv["probe_in_bundle_script"]:
        reasons.append("probe_in_bundle_script=true")
    if host_bin and inv["host_version_line"] != "comma-station-pion 0.1.0 roles:full commands:run,enroll,status,id,channel,comma-client,computer-use":
        reasons.append(f"unexpected host --version: {inv['host_version_line']!r}")

    ok = len(reasons) == 0
    rpath.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    if not ok:
        print(f"FAIL: finalize rejected report ({'; '.join(reasons)})", file=sys.stderr)
        return 1
    print(f"FINALIZED: {rpath} launcher_passed=true launcher_tests={len(tests_list)} invariants_ok=true")
    return 0


def run_parity(args: argparse.Namespace) -> int:
    probe_bin = Path(args.probe).resolve()
    if not probe_bin.is_file():
        raise RuntimeError(f"probe binary not found: {probe_bin}")

    node_bin = args.node or os.environ.get("COMMA_STATION_NODE") or shutil.which("node") or ""
    if not node_bin:
        raise RuntimeError("node binary not found (pass --node or set COMMA_STATION_NODE)")

    node_version = subprocess.check_output([node_bin, "-v"], text=True, encoding="utf-8").strip()
    expected_node = args.expected_node_version.strip()
    if not expected_node and DEFAULT_NODE_VERSION_FILE.is_file():
        expected_node = DEFAULT_NODE_VERSION_FILE.read_text(encoding="utf-8").strip()
    if not node_version.startswith("v24."):
        raise RuntimeError(f"node major version must be v24.*, got {node_version} ({node_bin})")
    if expected_node:
        exp_tag = expected_node if expected_node.startswith("v") else f"v{expected_node}"
        if node_version != exp_tag:
            raise RuntimeError(
                f"node version mismatch: expected {exp_tag} (from .node-version), got {node_version} ({node_bin})"
            )

    message_ts = Path(args.message_ts).resolve()
    if not message_ts.is_file():
        raise RuntimeError(f"message.ts not found: {message_ts}")
    actual_msg_sha = sha256_file(message_ts, normalize_lf=True)
    if actual_msg_sha != EXPECTED_MESSAGE_TS_SHA256:
        raise RuntimeError(
            f"message.ts LF SHA-256 mismatch: expected {EXPECTED_MESSAGE_TS_SHA256}, got {actual_msg_sha}"
        )

    fixture_path = Path(args.fixture).resolve()
    if not fixture_path.is_file():
        raise RuntimeError(f"fixture file not found: {fixture_path}")
    fixture_sha = sha256_file(fixture_path, normalize_lf=True)

    pion_version = ""
    pionc_bin = shutil.which("pionc2") or os.environ.get("PIONC", "")
    if pionc_bin and Path(pionc_bin).is_file():
        try:
            pion_version = subprocess.check_output([pionc_bin, "--version"], text=True, encoding="utf-8").strip()
        except subprocess.SubprocessError:
            pion_version = ""

    # Parse fixture strictly with LF-only line splitting & reject unknown kinds / duplicate IDs
    raw_lines = split_jsonl_lines(fixture_path.read_text(encoding="utf-8"))
    raw_vectors: list[dict[str, Any]] = []
    seen_fixture_ids: set[str] = set()
    fixture_family_counts: dict[str, int] = {}
    for idx, line in enumerate(raw_lines, start=1):
        obj = json.loads(line)
        cid = obj.get("case_id")
        kind = obj.get("kind")
        fam = obj.get("family")
        if not isinstance(cid, str) or not cid:
            raise RuntimeError(f"fixture line {idx}: missing case_id")
        if cid in seen_fixture_ids:
            raise RuntimeError(f"fixture line {idx}: duplicate case_id {cid}")
        seen_fixture_ids.add(cid)
        if kind not in ALLOWED_FIXTURE_KINDS:
            raise RuntimeError(f"fixture line {idx} ({cid}): unknown kind '{kind}'")
        if not isinstance(fam, str) or fam not in REQUIRED_FAMILIES:
            raise RuntimeError(f"fixture line {idx} ({cid}): unknown family '{fam}'")
        fixture_family_counts[fam] = fixture_family_counts.get(fam, 0) + 1
        raw_vectors.append(obj)

    missing_fixture_families = [f for f in REQUIRED_FIXTURE_FAMILIES if fixture_family_counts.get(f, 0) == 0]
    if missing_fixture_families:
        raise RuntimeError(f"fixture missing required families: {', '.join(missing_fixture_families)}")

    rng = random.Random(args.seed)
    w06_generated = build_w06_cases(rng)
    w12_ordered, _w12_sentinel = build_w12_ordered_batch()
    all_fixture_and_w06 = raw_vectors + w06_generated

    parity_encode_cases = [v for v in all_fixture_and_w06 if v["kind"] == "parity_encode"]
    negative_binary_cases = [v for v in all_fixture_and_w06 if v["kind"] == "negative_binary"]
    decode_valid_cases = [v for v in all_fixture_and_w06 if v["kind"] == "decode_valid_binary"]
    malformed_div_cases = [v for v in all_fixture_and_w06 if v["kind"] == "malformed_divergence"]
    b64_div_cases = [v for v in all_fixture_and_w06 if v["kind"] == "edge_base64_divergence"]
    relay_decode_cases = [v for v in all_fixture_and_w06 if v["kind"] == "relay_decode"]
    relay_encode_cases = [v for v in all_fixture_and_w06 if v["kind"] == "relay_encode"]
    w11_sequence_cases = [v for v in raw_vectors if v["kind"] == "sequence_item"]

    # Sanity check: 0 fixture items dropped
    dispatched_fixture_count = (
        len([v for v in raw_vectors if v["kind"] == "parity_encode"])
        + len(negative_binary_cases)
        + len(decode_valid_cases)
        + len(malformed_div_cases)
        + len(b64_div_cases)
        + len(relay_decode_cases)
        + len([v for v in raw_vectors if v["kind"] == "relay_encode"])
        + len(w11_sequence_cases)
    )
    if dispatched_fixture_count != len(raw_vectors):
        raise RuntimeError(
            f"fixture dispatch mismatch: parsed={len(raw_vectors)} dispatched={dispatched_fixture_count}"
        )

    # Enforce independently frozen minimum coverage matrices & W11 order (P1-A & P1-C)
    validate_fixture_minimum_matrix(raw_vectors)

    failures: list[dict[str, Any]] = []
    malformed_divergences: list[dict[str, Any]] = []
    family_executed: dict[str, int] = {}
    node_call_count = 0
    fixed_relay_vector_count = len(relay_decode_cases) + len(relay_encode_cases) + len(
        [c for c in w11_sequence_cases if c["seq_op"] == "decode_relay"]
    )
    total_checked = 0
    passed_count = 0
    failed_checks_count = 0
    structural_failure_count = 0
    skipped_count = 0

    def record_family(fam: str, n: int = 1) -> None:
        family_executed[fam] = family_executed.get(fam, 0) + n

    def record_batch_structural_failures(batch_failures: list[dict[str, Any]]) -> None:
        """P2-A: Every batch structural integrity violation counts into failed & total_cases."""
        nonlocal total_checked, failed_checks_count, structural_failure_count
        for bf in batch_failures:
            failures.append(bf)
            if bf.get("reason") != "missing_case_id":
                total_checked += 1
                failed_checks_count += 1
                structural_failure_count += 1

    # ── 1. Encode parity (W01-W06) + per-case bidirectional cross-decode ──
    node_encode_rows, n_enc_calls = node_encode_outgoing_batch(node_bin, message_ts, parity_encode_cases)
    node_call_count += n_enc_calls
    pion_encode_inputs = [
        {
            "case_id": c["case_id"],
            "op": "encode_outgoing",
            "message": c["message"],
            "data_kind": c["data_kind"],
            "bytes_hex": c["bytes_hex"],
            "can_send_binary": c["can_send_binary"],
            "peer_binary_streams": c["peer_binary_streams"],
        }
        for c in parity_encode_cases
    ]
    pion_encode_rows = run_pion_batch(probe_bin, pion_encode_inputs)

    if args.inject_fault:
        t_idx = next(i for i, c in enumerate(parity_encode_cases) if c["case_id"] == "W04_canonical_binary")
        if args.inject_fault == "byte_flip":
            b = bytearray(bytes.fromhex(pion_encode_rows[t_idx]["frame_hex"]))
            b[-1] ^= 0x01
            pion_encode_rows[t_idx]["frame_hex"] = bytes(b).hex()
        elif args.inject_fault == "missing_case_id":
            pion_encode_rows = [r for i, r in enumerate(pion_encode_rows) if i != t_idx]
        elif args.inject_fault == "wrong_kind":
            pion_encode_rows[t_idx]["kind"] = "text"

    enc_passed_ids, enc_batch_failures, enc_case_failures = compare_encode_results(
        parity_encode_cases, node_encode_rows, pion_encode_rows
    )
    record_batch_structural_failures(enc_batch_failures)
    failures.extend(enc_case_failures)
    enc_failures = enc_batch_failures + enc_case_failures

    node_enc_map = {r["case_id"]: r for r in node_encode_rows}
    pion_enc_map = {r["case_id"]: r for r in pion_encode_rows}

    node_to_pion_inputs: list[dict[str, Any]] = []
    pion_to_node_bin_inputs: list[dict[str, Any]] = []
    pion_to_node_text_inputs: list[dict[str, Any]] = []
    sb_target_cases: list[dict[str, Any]] = []
    cross_cases: list[dict[str, Any]] = []

    for c in parity_encode_cases:
        cid = c["case_id"]
        fam = c["family"]
        record_family(fam, 1)
        total_checked += 1
        # Planned dependent checks for this encode case: n2p + p2n + optional stream_bytes fallback
        nr = node_enc_map.get(cid)
        needs_sb = (nr is not None and nr["kind"] == "text" and c["data_kind"] == "bytes")
        dep_checks = 2 + (1 if needs_sb else 0)
        if cid in enc_passed_ids:
            passed_count += 1
            cross_cases.append(c)
            pr = pion_enc_map[cid]
            assert nr is not None
            if nr["kind"] == "binary":
                node_to_pion_inputs.append(
                    {"case_id": f"{cid}__n2p", "op": "decode_binary", "frame_hex": nr["frame_hex"]}
                )
                pion_to_node_bin_inputs.append(
                    {"case_id": f"{cid}__p2n", "op": "readBinaryStreamFrame", "frame_hex": pr["frame_hex"]}
                )
            else:
                node_text = bytes.fromhex(nr["frame_hex"]).decode("utf-8")
                node_to_pion_inputs.append(
                    {"case_id": f"{cid}__n2p", "op": "decode_text", "text": node_text}
                )
                pion_to_node_text_inputs.append(
                    {"case_id": f"{cid}__p2n", "op": "parseJson", "frame_hex": pr["frame_hex"]}
                )
                if needs_sb:
                    sb_target_cases.append(c)
        else:
            failed_checks_count += 1
            total_checked += dep_checks
            skipped_count += dep_checks

    # Run Node -> Pion (text+binary) and Pion -> Node (binary + ALL text frames via Node JSON.parse)
    n2p_rows = run_pion_batch(probe_bin, node_to_pion_inputs)
    p2n_bin_rows = run_node_batch(node_bin, message_ts, pion_to_node_bin_inputs)
    p2n_text_rows = run_node_batch(node_bin, message_ts, pion_to_node_text_inputs)
    node_call_count += len(pion_to_node_bin_inputs) + len(pion_to_node_text_inputs)

    n2p_map, f_n2p = index_results_strict([x["case_id"] for x in node_to_pion_inputs], n2p_rows, "pion_n2p")
    p2n_bin_map, f_p2n_bin = index_results_strict(
        [x["case_id"] for x in pion_to_node_bin_inputs], p2n_bin_rows, "node_p2n_binary"
    )
    p2n_text_map, f_p2n_text = index_results_strict(
        [x["case_id"] for x in pion_to_node_text_inputs], p2n_text_rows, "node_p2n_text"
    )
    record_batch_structural_failures(f_n2p + f_p2n_bin + f_p2n_text)

    n2p_text_received = 0
    n2p_binary_received = 0
    p2n_text_received = 0
    p2n_binary_received = 0
    p2n_parsed_text_heads: dict[str, Any] = {}

    for c in cross_cases:
        cid = c["case_id"]
        fam = c["family"]
        nr = node_enc_map[cid]
        pr = pion_enc_map[cid]
        n2p = n2p_map.get(f"{cid}__n2p")

        # Node -> Pion check
        total_checked += 1
        record_family(fam, 1)
        if not n2p:
            failed_checks_count += 1
        elif nr["kind"] == "binary":
            n2p_binary_received += 1
            exp_tail = bytes.fromhex(c["bytes_hex"])
            if (
                n2p["kind"] != "stream"
                or n2p.get("data_kind") != "bytes"
                or n2p.get("error_class", "") != ""
                or not semantic_json_equal(n2p["head"], nr["head"])
            ):
                diff_info = json_diff_details(nr["head"], n2p.get("head"))
                failures.append(
                    {
                        "case_id": f"{cid}__n2p",
                        "reason": f"n2p_stream_mismatch: kind={n2p['kind']} data_kind={n2p.get('data_kind')} err={n2p.get('error_class')}",
                        **diff_info,
                        "input": c,
                        "expected_head": nr["head"],
                        "got_head": n2p.get("head"),
                    }
                )
                failed_checks_count += 1
            elif bytes.fromhex(n2p["bytes_hex"]) != exp_tail:
                failures.append(
                    {
                        "case_id": f"{cid}__n2p",
                        "reason": "n2p_stream_bytes_mismatch",
                        "diff_offset": first_diff_offset(exp_tail, bytes.fromhex(n2p["bytes_hex"])),
                        "diff_offset_basis": "payload_bytes",
                        "input": c,
                    }
                )
                failed_checks_count += 1
            else:
                passed_count += 1
        else:
            n2p_text_received += 1
            if n2p["kind"] != "text" or n2p.get("error_class", "") != "" or not semantic_json_equal(n2p["head"], nr["head"]):
                pion_raw = bytes.fromhex(pr["frame_hex"]) if pr.get("frame_hex") else None
                node_raw = bytes.fromhex(nr["frame_hex"]) if nr.get("frame_hex") else None
                diff_info = json_diff_details(nr["head"], n2p.get("head"), pion_raw, node_raw)
                failures.append(
                    {
                        "case_id": f"{cid}__n2p",
                        "reason": "n2p_text_mismatch",
                        **diff_info,
                        "input": c,
                        "expected_head": nr["head"],
                        "got_head": n2p.get("head"),
                    }
                )
                failed_checks_count += 1
            else:
                passed_count += 1

        # Pion -> Node check
        total_checked += 1
        record_family(fam, 1)
        if nr["kind"] == "binary":
            p2n = p2n_bin_map.get(f"{cid}__p2n")
            exp_tail = bytes.fromhex(c["bytes_hex"])
            if not p2n:
                failed_checks_count += 1
            else:
                p2n_binary_received += 1
                p2n_head = json.loads(bytes.fromhex(p2n["head_utf8_hex"]).decode("utf-8")) if p2n["head_utf8_hex"] else None
                if p2n["kind"] != "stream" or not semantic_json_equal(p2n_head, pr["head"]):
                    diff_info = json_diff_details(pr["head"], p2n_head)
                    failures.append(
                        {
                            "case_id": f"{cid}__p2n",
                            "reason": "p2n_stream_head_mismatch",
                            **diff_info,
                            "input": c,
                        }
                    )
                    failed_checks_count += 1
                elif bytes.fromhex(p2n["bytes_hex"]) != exp_tail:
                    failures.append(
                        {
                            "case_id": f"{cid}__p2n",
                            "reason": "p2n_stream_bytes_mismatch",
                            "diff_offset": first_diff_offset(exp_tail, bytes.fromhex(p2n["bytes_hex"])),
                            "diff_offset_basis": "payload_bytes",
                            "input": c,
                        }
                    )
                    failed_checks_count += 1
                else:
                    passed_count += 1
        else:
            # P1-B: All Pion text frames are genuinely parsed by Node stdlib JSON.parse
            p2n = p2n_text_map.get(f"{cid}__p2n")
            pion_raw_bytes = bytes.fromhex(pr["frame_hex"])
            node_raw_bytes = bytes.fromhex(nr["frame_hex"])
            if not p2n:
                failed_checks_count += 1
            else:
                p2n_text_received += 1
                if p2n["kind"] != "text" or p2n.get("error_class", "") != "" or not p2n.get("head_utf8_hex"):
                    off = first_diff_offset(node_raw_bytes, pion_raw_bytes)
                    failures.append(
                        {
                            "case_id": f"{cid}__p2n",
                            "reason": f"p2n_text_invalid_json: kind={p2n['kind']} err={p2n.get('error_class')}",
                            "diff_offset": max(off, 0),
                            "diff_offset_basis": "raw_frame_bytes",
                            "input": c,
                        }
                    )
                    failed_checks_count += 1
                else:
                    p2n_obj = json.loads(bytes.fromhex(p2n["head_utf8_hex"]).decode("utf-8"))
                    p2n_parsed_text_heads[cid] = p2n_obj
                    if not semantic_json_equal(p2n_obj, nr["head"]):
                        diff_info = json_diff_details(nr["head"], p2n_obj, node_raw_bytes, pion_raw_bytes)
                        failures.append(
                            {
                                "case_id": f"{cid}__p2n",
                                "reason": "p2n_text_mismatch",
                                **diff_info,
                                "input": c,
                                "expected_head": nr["head"],
                                "got_head": p2n_obj,
                            }
                        )
                        failed_checks_count += 1
                    else:
                        passed_count += 1

    # Assert cross-decode completeness per direction & frame kind (P1-B: fails if text batch omitted)
    expected_text_cross = sum(1 for c in cross_cases if node_enc_map[c["case_id"]]["kind"] == "text")
    expected_bin_cross = sum(1 for c in cross_cases if node_enc_map[c["case_id"]]["kind"] == "binary")
    if (
        n2p_text_received != expected_text_cross
        or n2p_binary_received != expected_bin_cross
        or p2n_text_received != expected_text_cross
        or p2n_binary_received != expected_bin_cross
        or (not enc_failures and (expected_text_cross == 0 or expected_bin_cross == 0))
    ):
        failures.append(
            {
                "case_id": "cross_decode_completeness",
                "reason": (
                    f"cross_decode_count_mismatch: expected_text={expected_text_cross} expected_binary={expected_bin_cross} "
                    f"n2p=({n2p_text_received},{n2p_binary_received}) p2n=({p2n_text_received},{p2n_binary_received})"
                ),
                "diff_offset": 0,
            }
        )
        total_checked += 1
        failed_checks_count += 1

    # stream_bytes verification (P1-B: Node streamBytes consumes Node-parsed Pion text; Pion stream_bytes consumes Node text)
    n2p_sb_received = 0
    p2n_sb_received = 0
    if sb_target_cases:
        node_sb_req: list[dict[str, Any]] = []
        pion_sb_req: list[dict[str, Any]] = []
        runnable_sb_cases: list[dict[str, Any]] = []
        for base_c in sb_target_cases:
            cid = base_c["case_id"]
            sb_cid = f"{cid}__sb"
            nr = node_enc_map[cid]
            p2n_obj = p2n_parsed_text_heads.get(cid)
            if p2n_obj is None:
                total_checked += 1
                record_family(base_c["family"], 1)
                skipped_count += 1
                continue
            runnable_sb_cases.append(base_c)
            p2n_has_data = bool(isinstance(p2n_obj, dict) and isinstance(p2n_obj.get("stream"), dict) and p2n_obj["stream"].get("data"))
            node_sb_req.append(
                {
                    "case_id": sb_cid,
                    "op": "streamBytes",
                    "message": p2n_obj,
                    "data_kind": "text" if p2n_has_data else "absent",
                    "bytes_hex": "",
                }
            )
            node_has_data = bool(nr["head"].get("stream", {}).get("data"))
            pion_sb_req.append(
                {
                    "case_id": sb_cid,
                    "op": "stream_bytes",
                    "message": nr["head"],
                    "data_kind": "text" if node_has_data else "absent",
                    "bytes_hex": "",
                }
            )
        sb_node = run_node_batch(node_bin, message_ts, node_sb_req)
        node_call_count += len(node_sb_req)
        sb_pion = run_pion_batch(probe_bin, pion_sb_req)
        sb_ids = [f"{c['case_id']}__sb" for c in runnable_sb_cases]
        sb_n_map, f_sbn = index_results_strict(sb_ids, sb_node, "node_sb")
        sb_p_map, f_sbp = index_results_strict(sb_ids, sb_pion, "pion_sb")
        record_batch_structural_failures(f_sbn + f_sbp)
        for base_c in runnable_sb_cases:
            sb_cid = f"{base_c['case_id']}__sb"
            total_checked += 1
            record_family(base_c["family"], 1)
            sn = sb_n_map.get(sb_cid)
            sp = sb_p_map.get(sb_cid)
            if not sn or not sp:
                failed_checks_count += 1
                continue
            p2n_sb_received += 1
            n2p_sb_received += 1
            exp = bytes.fromhex(base_c["bytes_hex"])
            bn = bytes.fromhex(sn["bytes_hex"])
            if sp["kind"] != "bytes" or sp.get("data_kind") != "bytes" or sp.get("error_class", "") != "":
                failures.append(
                    {
                        "case_id": sb_cid,
                        "reason": f"stream_bytes_tristate_mismatch: kind={sp['kind']} data_kind={sp.get('data_kind')} err={sp.get('error_class')}",
                        "diff_offset": 0,
                        "input": base_c,
                    }
                )
                failed_checks_count += 1
                continue
            bp = bytes.fromhex(sp["bytes_hex"])
            if bn != exp or bp != exp:
                failures.append(
                    {
                        "case_id": sb_cid,
                        "reason": "stream_bytes_base64_mismatch",
                        "diff_offset": first_diff_offset(exp, bn if bn != exp else bp),
                        "diff_offset_basis": "payload_bytes",
                        "input": base_c,
                    }
                )
                failed_checks_count += 1
            else:
                passed_count += 1

    # ── 2. Negative & valid binary decode matrix (W07, W08, W09 valid) in exact fixture order ──
    bin_decode_cases = [
        v for v in all_fixture_and_w06 if v["kind"] in ("negative_binary", "decode_valid_binary")
    ]
    node_bin_rows = run_node_batch(
        node_bin,
        message_ts,
        [{"case_id": c["case_id"], "op": "readBinaryStreamFrame", "frame_hex": c["frame_hex"]} for c in bin_decode_cases],
    )
    node_call_count += len(bin_decode_cases)
    pion_bin_rows = run_pion_batch(
        probe_bin,
        [{"case_id": c["case_id"], "op": "decode_binary", "frame_hex": c["frame_hex"]} for c in bin_decode_cases],
    )
    nb_map, f_nb = index_results_strict([c["case_id"] for c in bin_decode_cases], node_bin_rows, "node_bin")
    pb_map, f_pb = index_results_strict([c["case_id"] for c in bin_decode_cases], pion_bin_rows, "pion_bin")
    record_batch_structural_failures(f_nb + f_pb)

    for c in bin_decode_cases:
        cid = c["case_id"]
        total_checked += 1
        record_family(c["family"], 1)
        nr = nb_map.get(cid)
        pr = pb_map.get(cid)
        if not nr or not pr:
            failed_checks_count += 1
            continue
        if c["kind"] == "negative_binary":
            exp_kind = c["expected_kind"]
            exp_dk = "error" if exp_kind == "invalid_json" else "none"
            if nr["kind"] != exp_kind or pr["kind"] != exp_kind or pr.get("data_kind") != exp_dk:
                failures.append(
                    {
                        "case_id": cid,
                        "reason": f"negative_class_mismatch: expected={exp_kind}/{exp_dk} node={nr['kind']} pion={pr['kind']}/{pr.get('data_kind')}",
                        "diff_offset": 0,
                        "input": c,
                    }
                )
                failed_checks_count += 1
            else:
                passed_count += 1
        else:
            exp_tail = bytes.fromhex(c["expected_bytes_hex"])
            n_head = json.loads(bytes.fromhex(nr["head_utf8_hex"]).decode("utf-8")) if nr["head_utf8_hex"] else None
            if (
                nr["kind"] != "stream"
                or pr["kind"] != "stream"
                or pr.get("data_kind") != "bytes"
                or pr.get("error_class", "") != ""
                or not semantic_json_equal(n_head, c["expected_head"])
                or not semantic_json_equal(pr["head"], c["expected_head"])
            ):
                diff_info = json_diff_details(c["expected_head"], pr.get("head"))
                failures.append(
                    {
                        "case_id": cid,
                        "reason": "valid_binary_decode_head_mismatch",
                        **diff_info,
                        "input": c,
                        "expected_head": c["expected_head"],
                        "node_head": n_head,
                        "pion_head": pr.get("head"),
                    }
                )
                failed_checks_count += 1
            elif bytes.fromhex(nr["bytes_hex"]) != exp_tail or bytes.fromhex(pr["bytes_hex"]) != exp_tail:
                failures.append(
                    {
                        "case_id": cid,
                        "reason": "valid_binary_decode_tail_mismatch",
                        "diff_offset": first_diff_offset(exp_tail, bytes.fromhex(pr["bytes_hex"])),
                        "diff_offset_basis": "payload_bytes",
                        "input": c,
                    }
                )
                failed_checks_count += 1
            else:
                passed_count += 1

    # ── 3. W09 / P2-5 Explicit malformed & boundary divergences (binary + base64) ──
    div_node = run_node_batch(
        node_bin,
        message_ts,
        [{"case_id": c["case_id"], "op": "readBinaryStreamFrame", "frame_hex": c["frame_hex"]} for c in malformed_div_cases],
    )
    node_call_count += len(malformed_div_cases)
    div_pion = run_pion_batch(
        probe_bin,
        [{"case_id": c["case_id"], "op": "decode_binary", "frame_hex": c["frame_hex"]} for c in malformed_div_cases],
    )
    dn_map, f_dn = index_results_strict([c["case_id"] for c in malformed_div_cases], div_node, "node_div")
    dp_map, f_dp = index_results_strict([c["case_id"] for c in malformed_div_cases], div_pion, "pion_div")
    record_batch_structural_failures(f_dn + f_dp)

    for c in malformed_div_cases:
        cid = c["case_id"]
        total_checked += 1
        record_family(c["family"], 1)
        nr = dn_map.get(cid)
        pr = dp_map.get(cid)
        if not nr or not pr:
            failed_checks_count += 1
            continue
        subkind = c["subkind"]
        if subkind == "binary_array_stream":
            ok = (
                nr["kind"] == c["expected_node_kind"]
                and nr.get("stream_is_array") is c["expected_node_stream_is_array"]
                and nr["bytes_hex"] == c["expected_tail_hex"]
                and pr["kind"] == c["expected_pion_kind"]
                and pr.get("error_class") == c["expected_pion_error_class"]
            )
            node_desc = "accepts_array_as_object_and_attaches_data"
            pion_desc = f"{pr['kind']}:{pr.get('error_class')}"
        elif subkind in ("binary_invalid_utf8_in_string", "binary_lone_surrogate"):
            ok = (
                nr["kind"] == c["expected_node_kind"]
                and nr["bytes_hex"] == c["expected_tail_hex"]
                and pr["kind"] == c["expected_pion_kind"]
                and pr.get("error_class") == c["expected_pion_error_class"]
            )
            node_desc = f"{nr['kind']}(lenient_utf8_or_utf16)"
            pion_desc = f"{pr['kind']}:{pr.get('error_class')}"
        elif subkind == "binary_i64_precision":
            n_head = json.loads(bytes.fromhex(nr["head_utf8_hex"]).decode("utf-8")) if nr["head_utf8_hex"] else None
            p_head = pr.get("head")
            ok = (
                nr["kind"] == c["expected_node_kind"]
                and pr["kind"] == c["expected_pion_kind"]
                and pr.get("data_kind") == "bytes"
                and n_head is not None
                and n_head.get("stream", {}).get("seq") == c["expected_node_seq"]
                and p_head is not None
                and p_head.get("stream", {}).get("seq") == c["expected_pion_seq"]
                and nr["bytes_hex"] == c["expected_tail_hex"]
                and pr["bytes_hex"] == c["expected_tail_hex"]
            )
            node_desc = f"ieee754_rounded_seq={c['expected_node_seq']}"
            pion_desc = f"exact_i64_seq={c['expected_pion_seq']}"
        else:
            ok = False
            node_desc = "unknown"
            pion_desc = "unknown"

        if not ok:
            failures.append(
                {
                    "case_id": cid,
                    "reason": f"malformed_divergence_contract_changed: node={nr} pion={pr}",
                    "diff_offset": 0,
                    "input": c,
                }
            )
            failed_checks_count += 1
        else:
            malformed_divergences.append(
                {
                    "case_id": cid,
                    "family": c["family"],
                    "subkind": subkind,
                    "frame_hex": c["frame_hex"],
                    "node_behavior": node_desc,
                    "pion_behavior": pion_desc,
                    "salix_contract": c["salix_contract"],
                }
            )

    # Non-canonical base64 divergences (P2-5)
    b64_node_req = [
        {"case_id": c["case_id"], "op": "streamBytes", "message": {"stream": {"data": c["data_text"]}}, "data_kind": "text", "bytes_hex": ""}
        for c in b64_div_cases
    ]
    b64_pion_req = [
        {"case_id": c["case_id"], "op": "stream_bytes", "message": {"stream": {"data": c["data_text"]}}, "data_kind": "text", "bytes_hex": ""}
        for c in b64_div_cases
    ]
    b64_node = run_node_batch(node_bin, message_ts, b64_node_req)
    node_call_count += len(b64_node_req)
    b64_pion = run_pion_batch(probe_bin, b64_pion_req)
    bn_map, f_b64n = index_results_strict([c["case_id"] for c in b64_div_cases], b64_node, "node_b64_div")
    bp_map, f_b64p = index_results_strict([c["case_id"] for c in b64_div_cases], b64_pion, "pion_b64_div")
    record_batch_structural_failures(f_b64n + f_b64p)

    for c in b64_div_cases:
        cid = c["case_id"]
        total_checked += 1
        record_family(c["family"], 1)
        nr = bn_map.get(cid)
        pr = bp_map.get(cid)
        if not nr or not pr:
            failed_checks_count += 1
            continue
        ok = (
            nr["bytes_hex"] == c["expected_node_bytes_hex"]
            and pr["kind"] == c["expected_pion_kind"]
            and pr.get("data_kind") == "error"
            and pr.get("error_class") == c["expected_pion_error_class"]
        )
        if not ok:
            failures.append(
                {
                    "case_id": cid,
                    "reason": f"base64_divergence_contract_changed: node={nr} pion={pr}",
                    "diff_offset": 0,
                    "input": c,
                }
            )
            failed_checks_count += 1
        else:
            malformed_divergences.append(
                {
                    "case_id": cid,
                    "family": c["family"],
                    "subkind": "non_canonical_base64",
                    "data_text": c["data_text"],
                    "node_behavior": f"lenient_decode:{nr['bytes_hex']}",
                    "pion_behavior": f"{pr['kind']}:{pr['error_class']}",
                    "salix_contract": c["salix_contract"],
                }
            )

    # ── 4. W10 fixed independent relay vectors ──
    relay_inputs: list[dict[str, Any]] = []
    for c in relay_decode_cases:
        relay_inputs.append({"case_id": c["case_id"], "op": "decode_binary", "frame_hex": c["frame_hex"]})
    for c in relay_encode_cases:
        relay_inputs.append(
            {
                "case_id": c["case_id"],
                "op": "encode_relay",
                "peer_hex": c["peer_hex"],
                "bytes_hex": c["bytes_hex"],
            }
        )
    relay_rows = run_pion_batch(probe_bin, relay_inputs)
    r_map, f_r = index_results_strict([x["case_id"] for x in relay_inputs], relay_rows, "pion_relay")
    record_batch_structural_failures(f_r)

    for c in relay_decode_cases:
        cid = c["case_id"]
        total_checked += 1
        record_family(c["family"], 1)
        pr = r_map.get(cid)
        if not pr:
            failed_checks_count += 1
            continue
        if pr["kind"] != c["expected_kind"]:
            failures.append(
                {
                    "case_id": cid,
                    "reason": f"relay_decode_kind_mismatch: expected={c['expected_kind']} got={pr['kind']}",
                    "diff_offset": 0,
                    "input": c,
                }
            )
            failed_checks_count += 1
        elif c["expected_kind"] == "relay":
            if pr.get("data_kind") != "bytes" or pr["peer_hex"] != c["expected_peer_hex"] or pr["bytes_hex"] != c["expected_bytes_hex"]:
                failures.append(
                    {
                        "case_id": cid,
                        "reason": "relay_decode_payload_mismatch",
                        "diff_offset": first_diff_offset(
                            bytes.fromhex(c["expected_peer_hex"] + c["expected_bytes_hex"]),
                            bytes.fromhex(pr["peer_hex"] + pr["bytes_hex"]),
                        ),
                        "input": c,
                    }
                )
                failed_checks_count += 1
            else:
                passed_count += 1
        else:
            passed_count += 1

    for c in relay_encode_cases:
        cid = c["case_id"]
        total_checked += 1
        record_family(c["family"], 1)
        pr = r_map.get(cid)
        if not pr:
            failed_checks_count += 1
            continue
        if pr["kind"] != c["expected_kind"]:
            failures.append(
                {
                    "case_id": cid,
                    "reason": f"relay_encode_kind_mismatch: expected={c['expected_kind']} got={pr['kind']}",
                    "diff_offset": 0,
                    "input": c,
                }
            )
            failed_checks_count += 1
        elif c["expected_kind"] == "binary":
            exp_b = bytes.fromhex(c["expected_frame_hex"])
            got_b = bytes.fromhex(pr["frame_hex"])
            if got_b != exp_b or pr.get("data_kind") != "bytes":
                failures.append(
                    {
                        "case_id": cid,
                        "reason": "relay_encode_bytes_mismatch",
                        "diff_offset": first_diff_offset(exp_b, got_b),
                        "input": c,
                    }
                )
                failed_checks_count += 1
            else:
                passed_count += 1
        else:
            if pr.get("error_class") != "invalid_relay_peer_length":
                failures.append(
                    {
                        "case_id": cid,
                        "reason": f"relay_encode_error_class_mismatch: got={pr.get('error_class')}",
                        "diff_offset": 0,
                        "input": c,
                    }
                )
                failed_checks_count += 1
            else:
                passed_count += 1

    # ── 5. P1-5 W11 SINGLE-PROCESS IN-ORDER MIXED 11-FRAME SEQUENCE ──
    # First materialize binary 0x02 frames using Node binaryStreamFrame, then replay ALL 11 frames
    # in their EXACT fixture order inside ONE single connector_wire_probe invocation.
    w11_node_bin_reqs = [
        {
            "case_id": c["case_id"],
            "op": "binaryStreamFrame",
            "message": c["message"],
            "data_kind": "bytes",
            "bytes_hex": c["bytes_hex"],
        }
        for c in w11_sequence_cases
        if c["seq_op"] == "node_bin_then_pion_decode"
    ]
    w11_node_bin_res = run_node_batch(node_bin, message_ts, w11_node_bin_reqs)
    node_call_count += len(w11_node_bin_reqs)
    w11_node_bin_map = {r["case_id"]: r for r in w11_node_bin_res}

    w11_probe_ordered_inputs: list[dict[str, Any]] = []
    for c in w11_sequence_cases:
        op = c["seq_op"]
        if op == "decode_text":
            w11_probe_ordered_inputs.append({"case_id": c["case_id"], "op": "decode_text", "text": c["text"]})
        elif op == "decode_relay":
            w11_probe_ordered_inputs.append({"case_id": c["case_id"], "op": "decode_binary", "frame_hex": c["frame_hex"]})
        elif op == "node_bin_then_pion_decode":
            nr = w11_node_bin_map[c["case_id"]]
            assert not nr["is_null"]
            w11_probe_ordered_inputs.append({"case_id": c["case_id"], "op": "decode_binary", "frame_hex": nr["frame_hex"]})
        else:
            raise RuntimeError(f"unknown W11 seq_op: {op}")

    w11_probe_rows = run_pion_batch(probe_bin, w11_probe_ordered_inputs)
    w11_map, f_w11 = index_results_strict([c["case_id"] for c in w11_sequence_cases], w11_probe_rows, "pion_w11_ordered")
    record_batch_structural_failures(f_w11)

    for idx, c in enumerate(w11_sequence_cases):
        cid = c["case_id"]
        spec = EXPECTED_W11_SEQUENCE[idx] if idx < len(EXPECTED_W11_SEQUENCE) else None
        total_checked += 1
        record_family("W11", 1)
        pr = w11_map.get(cid)
        # Verify exact positional order in the single-process output stream
        if not pr or idx >= len(w11_probe_rows) or w11_probe_rows[idx].get("case_id") != cid:
            failures.append(
                {
                    "case_id": cid,
                    "reason": f"w11_single_process_order_or_missing_at_index_{idx}",
                    "diff_offset": idx,
                    "input": c,
                }
            )
            failed_checks_count += 1
            continue
        op = spec["seq_op"] if spec else c["seq_op"]
        exp_dk = spec["expected_data_kind"] if spec else c["expected_data_kind"]
        if op == "decode_text":
            exp_head = spec["expected_head"] if spec else c["expected_head"]
            if (
                pr["kind"] != "text"
                or pr.get("data_kind") != exp_dk
                or pr.get("error_class", "") != ""
                or not semantic_json_equal(pr["head"], exp_head)
            ):
                diff_info = json_diff_details(exp_head, pr.get("head"))
                failures.append(
                    {"case_id": cid, "reason": "w11_text_frame_mismatch", **diff_info, "input": c}
                )
                failed_checks_count += 1
            else:
                passed_count += 1
        elif op == "decode_relay":
            exp_peer = spec["expected_peer_hex"] if spec else c["expected_peer_hex"]
            exp_bytes = spec["expected_bytes_hex"] if spec else c["expected_bytes_hex"]
            if (
                pr["kind"] != "relay"
                or pr.get("data_kind") != "bytes"
                or pr["peer_hex"] != exp_peer
                or pr["bytes_hex"] != exp_bytes
            ):
                failures.append(
                    {"case_id": cid, "reason": "w11_relay_frame_mismatch", "diff_offset": 0, "input": c}
                )
                failed_checks_count += 1
            else:
                passed_count += 1
        elif op == "node_bin_then_pion_decode":
            exp_head = spec["expected_head"] if spec else c["expected_head"]
            exp_tail = bytes.fromhex(spec["expected_bytes_hex"] if spec else c["bytes_hex"])
            if (
                pr["kind"] != "stream"
                or pr.get("data_kind") != "bytes"
                or pr.get("error_class", "") != ""
                or not semantic_json_equal(pr["head"], exp_head)
                or bytes.fromhex(pr["bytes_hex"]) != exp_tail
            ):
                if bytes.fromhex(pr.get("bytes_hex", "")) != exp_tail:
                    diff_info = {
                        "diff_offset": first_diff_offset(exp_tail, bytes.fromhex(pr.get("bytes_hex", ""))),
                        "diff_offset_basis": "payload_bytes",
                    }
                else:
                    diff_info = json_diff_details(exp_head, pr.get("head"))
                failures.append(
                    {"case_id": cid, "reason": "w11_binary_stream_mismatch", **diff_info, "input": c}
                )
                failed_checks_count += 1
            else:
                passed_count += 1

    # ── 6. P1-5 & P1-C W12 ALL 70 TRUNCATION POSITIONS + 12 LENGTH FLIPS + STRICT TRAILING SENTINEL ──
    w12_node_rows = run_node_batch(
        node_bin,
        message_ts,
        [{"case_id": c["case_id"], "op": "readBinaryStreamFrame", "frame_hex": c["frame_hex"]} for c in w12_ordered],
    )
    node_call_count += len(w12_ordered)
    w12_pion_rows = run_pion_batch(
        probe_bin,
        [{"case_id": c["case_id"], "op": "decode_binary", "frame_hex": c["frame_hex"]} for c in w12_ordered],
    )
    w12_n_map, f_w12n = index_results_strict([c["case_id"] for c in w12_ordered], w12_node_rows, "node_w12")
    w12_p_map, f_w12p = index_results_strict([c["case_id"] for c in w12_ordered], w12_pion_rows, "pion_w12")
    record_batch_structural_failures(f_w12n + f_w12p)

    # Track real executed & verified W12 truncation cuts and length flips from both Node & Pion
    w12_executed_cuts: set[int] = set()
    w12_executed_flips: set[tuple[int, int]] = set()
    w12_sentinel_passed = False
    w12_sentinel_is_last = (
        len(w12_ordered) > 0
        and w12_ordered[-1]["case_id"] == "W12_post_fuzz_sentinel"
        and w12_ordered[-1]["kind"] == "w12_trailing_sentinel"
        and len(w12_node_rows) == len(w12_ordered)
        and len(w12_pion_rows) == len(w12_ordered)
        and w12_node_rows[-1].get("case_id") == "W12_post_fuzz_sentinel"
        and w12_pion_rows[-1].get("case_id") == "W12_post_fuzz_sentinel"
    )

    for idx, c in enumerate(w12_ordered):
        cid = c["case_id"]
        total_checked += 1
        record_family("W12", 1)
        nr = w12_n_map.get(cid)
        pr = w12_p_map.get(cid)
        if not nr or not pr:
            failed_checks_count += 1
            continue
        if c["kind"] == "w12_trailing_sentinel":
            exp_tail = bytes.fromhex(c["expected_bytes_hex"])
            n_head = json.loads(bytes.fromhex(nr["head_utf8_hex"]).decode("utf-8")) if nr["head_utf8_hex"] else None
            if (
                idx != len(w12_ordered) - 1
                or nr["kind"] != "stream"
                or pr["kind"] != "stream"
                or pr.get("data_kind") != "bytes"
                or not semantic_json_equal(n_head, c["expected_head"])
                or not semantic_json_equal(pr["head"], c["expected_head"])
                or bytes.fromhex(nr["bytes_hex"]) != exp_tail
                or bytes.fromhex(pr["bytes_hex"]) != exp_tail
            ):
                failures.append(
                    {"case_id": cid, "reason": "w12_trailing_sentinel_failed", "diff_offset": 0, "input": c}
                )
                failed_checks_count += 1
            else:
                w12_sentinel_passed = True
                passed_count += 1
        else:
            if pr["kind"] == "relay" or pr["kind"] != nr["kind"]:
                failures.append(
                    {
                        "case_id": cid,
                        "reason": f"w12_fuzz_class_mismatch: node={nr['kind']} pion={pr['kind']}",
                        "diff_offset": 0,
                        "input": c,
                    }
                )
                failed_checks_count += 1
            else:
                passed_count += 1
                role = c.get("w12_role")
                raw_frame = bytes.fromhex(c["frame_hex"])
                if role == "truncation":
                    cut_len = c.get("cut_len")
                    if isinstance(cut_len, int) and raw_frame == W12_VALID_FRAME[:cut_len]:
                        w12_executed_cuts.add(cut_len)
                elif role == "length_flip":
                    b_idx = c.get("byte_idx")
                    mask = c.get("mask")
                    if isinstance(b_idx, int) and isinstance(mask, int) and 1 <= b_idx <= 4:
                        expected_mut = bytearray(W12_VALID_FRAME)
                        expected_mut[b_idx] ^= mask
                        if raw_frame == bytes(expected_mut):
                            w12_executed_flips.add((b_idx, mask))

    missing_w12_cuts = sorted(W12_EXPECTED_CUTS - w12_executed_cuts)
    if missing_w12_cuts:
        failures.append(
            {
                "case_id": "W12_coverage_truncations",
                "reason": (
                    f"w12_incomplete_truncation_coverage: executed={len(w12_executed_cuts)}/{len(W12_EXPECTED_CUTS)} "
                    f"missing_first={missing_w12_cuts[:10]}"
                ),
                "diff_offset": missing_w12_cuts[0],
            }
        )
        total_checked += 1
        failed_checks_count += 1

    missing_w12_flips = sorted(W12_EXPECTED_FLIPS - w12_executed_flips)
    if missing_w12_flips:
        failures.append(
            {
                "case_id": "W12_coverage_length_flips",
                "reason": (
                    f"w12_incomplete_length_flip_coverage: executed={len(w12_executed_flips)}/{len(W12_EXPECTED_FLIPS)} "
                    f"missing={missing_w12_flips}"
                ),
                "diff_offset": missing_w12_flips[0][0],
            }
        )
        total_checked += 1
        failed_checks_count += 1

    if not w12_sentinel_is_last or not w12_sentinel_passed:
        if not any(f.get("case_id") == "W12_post_fuzz_sentinel" for f in failures):
            failures.append(
                {
                    "case_id": "W12_post_fuzz_sentinel",
                    "reason": f"w12_trailing_sentinel_invalid: is_last={w12_sentinel_is_last} passed={w12_sentinel_passed}",
                    "diff_offset": 0,
                }
            )
            total_checked += 1
            failed_checks_count += 1

    # ── 7. W12 Comparator Fault-Injection Self-Checks ──
    mutation_executed = False
    mutation_passed = False
    mutation_checks: list[dict[str, Any]] = []
    if not args.inject_fault and not enc_failures:
        mutation_executed = True
        mutation_passed, mutation_checks = run_fault_injection_self_checks(
            parity_encode_cases, node_encode_rows, pion_encode_rows
        )
        if not mutation_passed:
            failures.append(
                {
                    "case_id": "W12_mutation_self_check",
                    "reason": "comparator_failed_to_detect_injected_fault",
                    "diff_offset": 0,
                    "checks": mutation_checks,
                }
            )
            total_checked += 1
            failed_checks_count += 1

    # ── 8. Strict Completeness & Exact Accounting Verification (P1-3 & P2-A) ──
    observed_families = sorted(k for k, v in family_executed.items() if v > 0)
    missing_executed_families = [f for f in REQUIRED_FAMILIES if family_executed.get(f, 0) == 0]
    if missing_executed_families:
        failures.append(
            {
                "case_id": "completeness_gate",
                "reason": f"missing_executed_families: {','.join(missing_executed_families)}",
                "diff_offset": 0,
            }
        )
        total_checked += 1
        failed_checks_count += 1

    accounted = passed_count + failed_checks_count + len(malformed_divergences) + skipped_count
    assert accounted == total_checked, (
        f"internal accounting mismatch: total={total_checked} != "
        f"passed({passed_count}) + failed({failed_checks_count}) + "
        f"known_malformed({len(malformed_divergences)}) + skipped({skipped_count})"
    )
    assert (len(failures) > 0) == (failed_checks_count > 0), (
        f"failure accounting mismatch: len(failures)={len(failures)} vs failed_checks_count={failed_checks_count}"
    )

    host_bin = Path(args.host_bin).resolve() if args.host_bin else None
    report = {
        "schema_version": 3,
        "os": platform.system().lower(),
        "machine": platform.machine(),
        "uname": f"{platform.system()} {platform.machine()}",
        "python_version": platform.python_version(),
        "node_version": node_version,
        "expected_node_version": f"v{expected_node.lstrip('v')}" if expected_node else "v24.*",
        "pion_version": pion_version,
        "probe_sha256": sha256_file(probe_bin),
        "message_ts_sha256": actual_msg_sha,
        "fixture_path": str(fixture_path.relative_to(REPO_ROOT)) if fixture_path.is_relative_to(REPO_ROOT) else str(fixture_path),
        "fixture_sha256": fixture_sha,
        "seed": args.seed,
        "families": observed_families,
        "family_counts": {k: family_executed[k] for k in observed_families},
        "negotiation_node_prod_coverage": {
            "mode": "python_orchestrated_over_message_ts_exports",
            "reason": "connection.ts:62 socketWriter requires Effect FrameSocket; S1 verifies negotiation switches in Python over message.ts binaryStreamFrame/encodeMessage exports without adding JS protocol logic",
        },
        "cross_decode_counts": {
            "node_to_pion": {
                "text": n2p_text_received,
                "binary": n2p_binary_received,
                "stream_bytes_from_node_text": n2p_sb_received,
            },
            "pion_to_node": {
                "text": p2n_text_received,
                "binary": p2n_binary_received,
                "stream_bytes_from_pion_text": p2n_sb_received,
            },
        },
        "counts": {
            "total_cases": total_checked,
            "passed": passed_count,
            "failed": failed_checks_count,
            "structural_failures": structural_failure_count,
            "known_malformed_divergences": len(malformed_divergences),
            "skipped": skipped_count,
            "node_calls": node_call_count,
            "fixed_relay_vectors": fixed_relay_vector_count,
            "w11_single_process_frames": len(w11_sequence_cases),
            "w12_truncation_cuts": len(w12_executed_cuts),
            "w12_length_flips": len(w12_executed_flips),
        },
        "known_malformed_divergences": malformed_divergences,
        "mutation_checks": {
            "executed": mutation_executed,
            "passed": mutation_passed,
            "cases": mutation_checks,
        },
        "invariants": check_repo_invariants(host_bin),
        "failures": failures,
    }

    write_outputs(args.report, args.failure_dir, report, failures)

    if failures or failed_checks_count > 0 or skipped_count > 0:
        first = failures[0] if failures else {"case_id": "<unknown>", "diff_offset": 0, "reason": "unknown"}
        print(
            f"FAIL: failed={failed_checks_count} skipped={skipped_count} total={total_checked}; "
            f"first case_id={first.get('case_id')} diff_offset={first.get('diff_offset')} reason={first.get('reason')}",
            file=sys.stderr,
        )
        return 1

    print(
        f"OK: total={total_checked} passed={passed_count} "
        f"known_malformed_divergences={len(malformed_divergences)} failed=0 skipped=0 "
        f"families={len(observed_families)}/12 node={node_version} "
        f"node_calls={node_call_count} p2n_text={p2n_text_received}/{expected_text_cross} "
        f"p2n_bin={p2n_binary_received}/{expected_bin_cross} "
        f"fixed_relay_vectors={fixed_relay_vector_count} "
        f"w11_ordered={len(w11_sequence_cases)} w12_cuts={len(w12_executed_cuts)} "
        f"w12_flips={len(w12_executed_flips)} mutation_checks={len(mutation_checks)}/{len(mutation_checks)}"
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--probe", default="", help="Path to connector_wire_probe executable")
    parser.add_argument("--host-bin", default="", help="Optional path to comma-station-pion executable for --version invariant check")
    parser.add_argument("--node", default="", help="Path to pinned Node executable")
    parser.add_argument("--expected-node-version", default="", help="Exact Node version to require (defaults to systems/station/.node-version)")
    parser.add_argument("--message-ts", default=str(DEFAULT_MESSAGE_TS), help="Path to systems/station/src/connector/message.ts")
    parser.add_argument("--fixture", default=str(DEFAULT_FIXTURE), help="Path to fixed JSONL vectors")
    parser.add_argument("--seed", type=int, default=DEFAULT_SEED, help="Deterministic PRNG seed")
    parser.add_argument("--report", default="", help="Path to write wire-parity JSON report")
    parser.add_argument("--failure-dir", default="", help="Directory to dump minimal failing sample if any")
    parser.add_argument(
        "--inject-fault",
        choices=("", "byte_flip", "missing_case_id", "wrong_kind"),
        default="",
        help="Intentionally inject a fault into probe output to verify non-zero failure reporting",
    )
    parser.add_argument("--finalize-report", default="", help="Existing report JSON to finalize with launcher & invariant results")
    parser.add_argument("--launcher-status", choices=("ok", "fail"), default="ok", help="Launcher verification status for --finalize-report")
    parser.add_argument("--launcher-tests", default="", help="Comma-separated launcher test names executed for --finalize-report")
    parser.add_argument("--require-launcher-tests", default="", help="Comma-separated launcher test names required to be present in --launcher-tests")
    args = parser.parse_args()

    if args.finalize_report:
        return finalize_existing_report(args)
    if not args.probe:
        print("error: --probe is required unless --finalize-report is used", file=sys.stderr)
        return 2

    try:
        return run_parity(args)
    except Exception as exc:
        err_record = {
            "case_id": "runner_exception",
            "reason": str(exc),
            "diff_offset": 0,
        }
        err_report = {
            "schema_version": 3,
            "os": platform.system().lower(),
            "machine": platform.machine(),
            "uname": f"{platform.system()} {platform.machine()}",
            "python_version": platform.python_version(),
            "families": [],
            "counts": {
                "total_cases": 1,
                "passed": 0,
                "failed": 1,
                "known_malformed_divergences": 0,
                "skipped": 0,
            },
            "mutation_checks": {"executed": False, "passed": False, "cases": []},
            "failures": [err_record],
        }
        write_outputs(args.report, args.failure_dir, err_report, [err_record])
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
