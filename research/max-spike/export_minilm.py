"""Export all-MiniLM-L6-v2 to a graph-only MEF, plus a test input and its answer.

Runs once, in the `ai-export` env. The MEF holds only the graph; the Mojo
side reads the weights from the untouched Hugging Face safetensors file.

    pixi run -e ai-export python research/max-spike/export_minilm.py <model_dir> <out_dir> [cpu|gpu]

Writes to <out_dir>:
    minilm-<device>.mef   the compiled graph
    tokens.txt            token ids of the test sentence, one per line
    reference.txt         its embedding from a plain NumPy BERT, one per line
"""

import json
import sys
import time
from pathlib import Path
from types import SimpleNamespace

import numpy as np
from max.driver import CPU, Accelerator
from max.dtype import DType
from max.engine import InferenceSession
from max.graph import DeviceRef, Graph
from max.graph.weights import SafetensorWeights
from max.pipelines.architectures.bert.graph import BertModel
from max.pipelines.architectures.bert.model_config import BertModelConfig
from max.pipelines.architectures.bert.weight_adapters import (
    convert_safetensor_state_dict,
)

SENTENCE = "dodo serves models from mojo"


def wordpiece(text: str, vocab: dict[str, int]) -> list[int]:
    """Lowercase, split on spaces, greedy longest match. Enough for SENTENCE."""
    ids = [vocab["[CLS]"]]
    for word in text.lower().split():
        start = 0
        while start < len(word):
            end = len(word)
            while end > start:
                piece = word[start:end]
                if start > 0:
                    piece = "##" + piece
                if piece in vocab:
                    break
                end -= 1
            if end == start:
                raise ValueError(f"no token for {word!r}")
            ids.append(vocab[piece])
            start = end
    ids.append(vocab["[SEP]"])
    return ids


def read_safetensors(path: Path) -> dict[str, np.ndarray]:
    """Reads float32 tensors straight from the file format, without MAX."""
    data = path.read_bytes()
    header_size = int.from_bytes(data[:8], "little")
    header = json.loads(data[8 : 8 + header_size])
    body = data[8 + header_size :]
    tensors = {}
    for name, info in header.items():
        if name == "__metadata__" or info["dtype"] != "F32":
            continue
        start, end = info["data_offsets"]
        flat = np.frombuffer(body[start:end], dtype=np.float32)
        tensors[name] = flat.reshape(info["shape"])
    return tensors


def layer_norm(x, weight, bias, eps):
    mean = x.mean(-1, keepdims=True)
    var = ((x - mean) ** 2).mean(-1, keepdims=True)
    return (x - mean) / np.sqrt(var + eps) * weight + bias


def norm(x, w: dict, name: str, cfg):
    """The layer norm stored under `name` in the weights."""
    weight = w[name + ".weight"]
    bias = w[name + ".bias"]
    return layer_norm(x, weight, bias, cfg.layer_norm_eps)


def write_lines(path: Path, values: list[str]) -> None:
    path.write_text("\n".join(values) + "\n")


def gelu(x):
    from math import erf

    return 0.5 * x * (1.0 + np.vectorize(erf)(x / np.sqrt(2.0)))


def numpy_bert(ids: list[int], w: dict, cfg) -> np.ndarray:
    """Mean-pooled BERT forward pass in plain NumPy, independent of MAX."""
    n = len(ids)
    x = (
        w["embeddings.word_embeddings.weight"][ids]
        + w["embeddings.position_embeddings.weight"][:n]
        + w["embeddings.token_type_embeddings.weight"][0]
    )
    x = norm(x, w, "embeddings.LayerNorm", cfg)
    heads = cfg.num_attention_heads
    size = cfg.hidden_size // heads
    for i in range(cfg.num_hidden_layers):
        p = f"encoder.layer.{i}."

        def linear(name, v):
            return v @ w[p + name + ".weight"].T + w[p + name + ".bias"]

        def split_heads(tensor):
            """(tokens, hidden) to (heads, tokens, head size)."""
            return tensor.reshape(n, heads, size).transpose(1, 0, 2)

        q = split_heads(linear("attention.self.query", x))
        k = split_heads(linear("attention.self.key", x))
        v = split_heads(linear("attention.self.value", x))
        scores = q @ k.transpose(0, 2, 1) / np.sqrt(size)
        scores = np.exp(scores - scores.max(-1, keepdims=True))
        scores = scores / scores.sum(-1, keepdims=True)
        context = (scores @ v).transpose(1, 0, 2).reshape(n, cfg.hidden_size)
        attended = linear("attention.output.dense", context)
        x = norm(attended + x, w, p + "attention.output.LayerNorm", cfg)
        hidden = gelu(linear("intermediate.dense", x))
        out = linear("output.dense", hidden)
        x = norm(out + x, w, p + "output.LayerNorm", cfg)
    return x.mean(0)


def main() -> None:
    model_dir = Path(sys.argv[1])
    out_dir = Path(sys.argv[2])
    device_name = sys.argv[3] if len(sys.argv) > 3 else "cpu"
    out_dir.mkdir(parents=True, exist_ok=True)

    hf = SimpleNamespace(**json.loads((model_dir / "config.json").read_text()))
    if device_name == "gpu":
        device_ref = DeviceRef.GPU(0)
        device = Accelerator(0)
    else:
        device_ref = DeviceRef.CPU()
        device = CPU()
    config = BertModelConfig(
        dtype=DType.float32,
        device=device_ref,
        pool_embeddings=True,
        huggingface_config=hf,
        max_seq_len=hf.max_position_embeddings,
    )

    weights = SafetensorWeights([model_dir / "model.safetensors"])
    state = convert_safetensor_state_dict(dict(weights.items()))
    model = BertModel(config)
    model.load_state_dict(state)
    with Graph("minilm", input_types=model.input_types()) as graph:
        graph.output(model(*graph.inputs))

    session = InferenceSession(devices=[device])
    started = time.perf_counter()
    compiled = session.compile(graph)
    print(f"compile s: {time.perf_counter() - started:.2f}")
    mef = out_dir / f"minilm-{device_name}.mef"
    compiled.export_mef(mef)
    print(f"wrote {mef} ({mef.stat().st_size} bytes)")

    vocab = {}
    for index, line in enumerate((model_dir / "vocab.txt").read_text().splitlines()):
        vocab[line] = index
    ids = wordpiece(SENTENCE, vocab)
    write_lines(out_dir / "tokens.txt", [str(i) for i in ids])

    raw = read_safetensors(model_dir / "model.safetensors")
    reference = numpy_bert(ids, raw, hf)
    write_lines(out_dir / "reference.txt", [f"{v:.8f}" for v in reference])
    print(f"tokens: {ids}")
    print(f"reference[:4]: {reference[:4]}")


if __name__ == "__main__":
    main()
