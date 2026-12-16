"""Shared pieces of the Clef 2 on Strata spike: snapshots, tokenizer, zero-copy BF16 loading, head, scoring.

Cloudflare's ``joint_schema_model.py`` is imported from the upstream snapshot and used unmodified.
The BF16 checkpoint (~112 GB) is larger than the spike's memory budget, so instead of
``load_release_model`` (which copies every weight into RAM) each parameter is bound to a read-only
memory map of its byte range in the safetensors shard. Pages are read on use and stay droppable page
cache. The one structural deviation: the PLE n-gram table is stored as ``split_ngram_parts`` tensors
and modelled as one ``nn.Embedding``; transformers concatenates them in RAM (~41 GB), so here a
``ShardedEmbedding`` gathers rows from the memory-mapped shards instead.
"""

from __future__ import annotations

import contextlib
import hashlib
import importlib.util
import json
import mmap
import struct
import sys
import warnings
from functools import cache
from pathlib import Path
from typing import Any

import torch
from huggingface_hub import snapshot_download

UPSTREAM = ("Cloudflare/clef-2", "0fe0dd34811ce7402715d7f37ea48ae3147394df")
STRATA = ("Xylolabs/clef-2-Strata", "de14b9a636680a3e8466562c7bd8ef4c5e6d4deb")
TEXT_PREFIX = "model.language_model."
TOKENIZER_FILES = (
    "tiktoken.model",
    "tokenization_qwen4.py",
    "encoding_qwen4.py",
    "tokenizer_config.json",
)
HERE = Path(__file__).resolve().parent
RESULTS = HERE / "results"


def snapshot(repo: tuple[str, str], allow_patterns: list[str] | None = None) -> Path:
    name, revision = repo
    return Path(snapshot_download(name, revision=revision, allow_patterns=allow_patterns, local_files_only=True))


@cache
def clef_module() -> Any:
    path = snapshot(UPSTREAM, ["joint_schema_model.py"]) / "joint_schema_model.py"
    spec = importlib.util.spec_from_file_location("joint_schema_model", path)
    if spec is None or spec.loader is None:
        raise ImportError(path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module  # its dataclasses resolve annotations through sys.modules
    spec.loader.exec_module(module)
    return module


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


@cache
def tokenizer() -> Any:
    """The Xylolabs tokenizer/ copy, after checking it is byte-identical to the upstream files."""
    from transformers import AutoTokenizer

    upstream = snapshot(UPSTREAM, list(TOKENIZER_FILES))
    local = snapshot(STRATA, [f"tokenizer/{name}" for name in TOKENIZER_FILES]) / "tokenizer"
    for name in TOKENIZER_FILES:
        if _sha256(upstream / name) != _sha256(local / name):
            raise RuntimeError(f"tokenizer/{name} differs from upstream")
    tok = AutoTokenizer.from_pretrained(str(local), trust_remote_code=True, local_files_only=True)
    if tok.pad_token_id is None:
        tok.pad_token = tok.eos_token
    return tok


def encode(record: dict[str, Any]) -> Any:
    return clef_module().encode_record(tokenizer(), record)


# ---- zero-copy safetensors

_DTYPES = {
    "BF16": torch.bfloat16,
    "F16": torch.float16,
    "F32": torch.float32,
    "I64": torch.int64,
    "I32": torch.int32,
}


@cache
def _mapped(path: Path) -> tuple[mmap.mmap, int, dict[str, Any]]:
    with path.open("rb") as handle:
        (header_len,) = struct.unpack("<Q", handle.read(8))
        header = json.loads(handle.read(header_len))
        mapped = mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ)
    return mapped, 8 + header_len, header


def mapped_tensor(path: Path, key: str) -> torch.Tensor:
    mapped, base, header = _mapped(path)
    entry = header[key]
    start, end = entry["data_offsets"]
    dtype = _DTYPES[entry["dtype"]]
    with warnings.catch_warnings():
        warnings.filterwarnings("ignore", message="The given buffer is not writable")
        flat = torch.frombuffer(mapped, dtype=dtype, count=(end - start) // dtype.itemsize, offset=base + start)
    return flat.view(entry["shape"])


class Checkpoint:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.weight_map: dict[str, str] = json.loads((root / "model.safetensors.index.json").read_text())["weight_map"]

    def tensor(self, key: str) -> torch.Tensor:
        return mapped_tensor(self.root / self.weight_map[key], key)


@contextlib.contextmanager
def parameters_on_meta():
    """Build modules with every parameter on the meta device; buffers stay real (several are computed in __init__)."""
    register = torch.nn.Module.register_parameter

    def to_meta(module: torch.nn.Module, name: str, param: torch.nn.Parameter | None) -> None:
        register(module, name, param)
        if param is not None:
            module._parameters[name] = torch.nn.Parameter(param.to("meta"), requires_grad=False)

    torch.nn.Module.register_parameter = to_meta
    try:
        yield
    finally:
        torch.nn.Module.register_parameter = register


class ShardedEmbedding(torch.nn.Module):
    """Row gather over the memory-mapped n-gram table shards, in place of one concatenated nn.Embedding."""

    def __init__(self, shards: list[torch.Tensor], rows: int, dim: int) -> None:
        super().__init__()
        self.shards = shards
        self.rows_per_shard = shards[0].shape[0]
        if any(shard.shape != (self.rows_per_shard, dim) for shard in shards):
            raise ValueError("n-gram shards differ in shape")
        if self.rows_per_shard * len(shards) != rows:
            raise ValueError(f"{len(shards)} shards x {self.rows_per_shard} rows != {rows}")
        # Qwen4MoeTextNGramEmbedding.forward reads `.weight.device` to place the ids.
        self.weight = torch.empty(0, dtype=shards[0].dtype)

    def forward(self, ids: torch.Tensor) -> torch.Tensor:
        flat = ids.reshape(-1)
        out = torch.empty((flat.numel(), self.shards[0].shape[1]), dtype=self.shards[0].dtype)
        shard_of = torch.div(flat, self.rows_per_shard, rounding_mode="floor")
        row_of = flat - shard_of * self.rows_per_shard
        for shard in torch.unique(shard_of).tolist():
            hit = shard_of == shard
            out[hit] = self.shards[shard][row_of[hit]]
        return out.view(*ids.shape, -1)


class TextLM(torch.nn.Module):
    """Shape that ClefModel.forward expects: `.model.language_model` and `get_output_embeddings()`."""

    def __init__(self, text_model: torch.nn.Module, lm_head: torch.Tensor) -> None:
        super().__init__()
        self.model = torch.nn.Module()
        self.model.language_model = text_model
        self.lm_head = torch.nn.Module()
        self.lm_head.weight = torch.nn.Parameter(lm_head, requires_grad=False)

    def get_output_embeddings(self) -> torch.nn.Module:
        return self.lm_head


def ngram_shard_keys(checkpoint: Checkpoint, layer: int) -> list[str]:
    stem = f"{TEXT_PREFIX}layers.{layer}.ple.ple_embedding.ngram_embedding.shard_"
    count = sum(1 for key in checkpoint.weight_map if key.startswith(stem))
    return [f"{stem}{index}.weight" for index in range(count)]


def load_text_model(checkpoint: Checkpoint) -> torch.nn.Module:
    from transformers import AutoConfig
    from transformers.models.qwen4_moe.modeling_qwen4_moe import Qwen4MoeTextModel

    config = AutoConfig.from_pretrained(checkpoint.root, local_files_only=True).text_config
    config._attn_implementation = "sdpa"
    with parameters_on_meta():
        model = Qwen4MoeTextModel(config)

    sharded: set[str] = set()
    for name, module in model.named_modules():
        if not name.endswith("ple_embedding"):
            continue
        layer = int(name.split(".")[1])
        old = module.ngram_embedding
        keys = ngram_shard_keys(checkpoint, layer)
        module.ngram_embedding = ShardedEmbedding([checkpoint.tensor(key) for key in keys], old.num_embeddings, old.embedding_dim)
        sharded.update(keys)

    bound = set(sharded)
    for key in checkpoint.weight_map:
        if not key.startswith(TEXT_PREFIX) or key in sharded:
            continue
        name = key[len(TEXT_PREFIX) :]
        owner_name, _, leaf = name.rpartition(".")
        owner = model.get_submodule(owner_name)
        tensor = checkpoint.tensor(key)
        if leaf in owner._parameters:
            if owner._parameters[leaf].shape != tensor.shape:
                raise ValueError(f"{key}: {tuple(tensor.shape)} vs {tuple(owner._parameters[leaf].shape)}")
            owner._parameters[leaf] = torch.nn.Parameter(tensor, requires_grad=False)
        elif leaf in owner._buffers:
            owner._buffers[leaf].copy_(tensor)
        else:
            raise KeyError(f"{key} has no slot in the model")
        bound.add(key)

    left = [name for name, param in model.named_parameters() if param.is_meta]
    if left:
        raise RuntimeError(f"parameters left on meta: {left[:5]} (+{len(left) - 5 if len(left) > 5 else 0})")
    return model.eval().requires_grad_(False)


def load_head(dtype: torch.dtype = torch.bfloat16) -> torch.nn.Module:
    """Exactly load_release_model's head path: config, strict state dict, cast."""
    from safetensors.torch import load_file

    root = snapshot(UPSTREAM, ["joint_head.safetensors", "joint_head_config.json"])
    head = clef_module().JointSchemaHead(**json.loads((root / "joint_head_config.json").read_text()))
    head.load_state_dict(load_file(root / "joint_head.safetensors"), strict=True)
    return head.to(dtype=dtype).eval().requires_grad_(False)


def upstream_checkpoint() -> Checkpoint:
    return Checkpoint(snapshot(UPSTREAM))


# ---- scoring


def answers(encoded: Any, logits: list[torch.Tensor]) -> dict[str, dict[str, Any]]:
    out = {}
    for question, question_logits in zip(encoded.questions, logits, strict=True):
        probs = question_logits.float().softmax(-1).tolist()
        out[question.question_id] = {
            "options": list(question.option_ids),
            "logits": [round(x, 6) for x in question_logits.float().tolist()],
            "probs": [round(x, 6) for x in probs],
            "winner": question.option_ids[max(range(len(probs)), key=probs.__getitem__)],
        }
    return out


def load_records(path: Path | None = None) -> list[dict[str, Any]]:
    path = path or HERE / "records.jsonl"
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]
