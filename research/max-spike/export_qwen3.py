"""Export Qwen3-0.6B's decode graph to a MEF, plus what the Mojo runner needs.

Runs once, in the `ai-export` env. It builds MAX's own Qwen3 pipeline
on the CPU or GPU, lets it generate greedily, and records along the way:

    pixi run -e ai-export python -I research/max-spike/export_qwen3.py <model_dir> <out_dir> [cpu|gpu]

The CPU graph runs in float32, the GPU graph in bfloat16.

Writes to <out_dir>:
    qwen3-*.mef       the decode graph (plus the pipeline's helper graphs)
    weights.txt       one line per graph weight: name, dtype, shape
    prompt.txt        prompt token ids, one per line
    reference.txt     the greedy continuation from Python MAX, one per line
    inputs.txt        the decode graph's inputs on its first two calls
"""

import sys
from pathlib import Path

from max.driver import DeviceSpec
from max.engine import InferenceSession, MefStore, Model
from max.pipelines.lib import PIPELINE_REGISTRY, PipelineArgs, PipelineConfig
from max.pipelines.lib.generate import generate

PROMPT = "The capital of France is"
NEW_TOKENS = 6
SHOWN_VALUES = 64
DECODE_INPUTS = 11  # the decode graph; the sampler graph takes fewer


def describe_inputs(model, inputs) -> list[str]:
    """One line per input: name, dtype, shape, device and its small values."""
    lines = []
    for meta, value in zip(model.input_metadata, inputs):
        line = f"{meta.name} {meta.dtype} {list(value.shape)} {value.device}"
        if value.num_elements <= SHOWN_VALUES:
            line += f" {value.to_numpy().flatten().tolist()}"
        lines.append(line)
    return lines


def main() -> None:
    model_dir = sys.argv[1]
    out_dir = Path(sys.argv[2])
    device_name = sys.argv[3] if len(sys.argv) > 3 else "cpu"
    out_dir.mkdir(parents=True, exist_ok=True)
    InferenceSession.default_mef_store = MefStore.for_export(str(out_dir))

    registries = []
    original_init_all = InferenceSession.init_all

    def recording_init_all(self, compiled, *, weights_registry=None):
        if weights_registry is not None:
            registries.append(dict(weights_registry))
        return original_init_all(self, compiled, weights_registry=weights_registry)

    InferenceSession.init_all = recording_init_all

    calls = []
    original_execute = Model.execute

    def recording_execute(self, *inputs):
        if len(inputs) == DECODE_INPUTS and len(calls) < 2:
            calls.append(describe_inputs(self, inputs))
        return original_execute(self, *inputs)

    Model.execute = recording_execute

    if device_name == "gpu":
        encoding = "bfloat16"
        device = DeviceSpec.accelerator()
    else:
        encoding = "float32"
        device = DeviceSpec.cpu()

    args = PipelineArgs(
        model_path=model_dir,
        quantization_encoding=encoding,
        max_length=256,
        device_specs=[device],
    )
    retrieved = PIPELINE_REGISTRY.retrieve_factory(PipelineConfig.from_args(args))
    pipeline = retrieved.factory()

    tokenizer = retrieved.tokenizer.delegate
    prompt = tokenizer.encode(PROMPT)
    result = generate(
        pipeline, [prompt], max_new_tokens=NEW_TOKENS, temperature=0.0, top_k=1
    )
    continuation = list(result.sequences[0][len(prompt) :])

    largest = max(registries, key=len)
    lines = []
    for name, value in sorted(largest.items()):
        shape = "x".join(str(d) for d in value.shape)
        lines.append(f"{name} {value.dtype} {shape}")
    (out_dir / "weights.txt").write_text("\n".join(lines) + "\n")
    (out_dir / "prompt.txt").write_text("\n".join(str(i) for i in prompt) + "\n")
    (out_dir / "reference.txt").write_text(
        "\n".join(str(i) for i in continuation) + "\n"
    )
    call_lines = []
    for index, call in enumerate(calls):
        call_lines.append(f"call {index}")
        call_lines.extend(call)
    (out_dir / "inputs.txt").write_text("\n".join(call_lines) + "\n")
    print(f"weights: {len(largest)}")
    print(f"prompt: {prompt}")
    print(f"continuation: {continuation} {tokenizer.decode(continuation)!r}")


if __name__ == "__main__":
    main()
