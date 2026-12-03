# MAX spike (ADR-0012)

Runs Hugging Face models from Mojo through the MAX C API (`libmax`), with
no Python at run time. Python runs once per model and device, to export the
compiled graph to a MEF file; the weights stay in the untouched
`model.safetensors`.

| File | What |
|---|---|
| `maxc.mojo` | Thin calls into the MAX C API |
| `export_minilm.py`, `run_minilm.mojo` | all-MiniLM-L6-v2 embeddings, checked against a NumPy BERT |
| `export_qwen3.py`, `run_qwen3.mojo` | Qwen3-0.6B greedy generation, checked against Python MAX |

## Models

```bash
pixi run -e ai-export hf download sentence-transformers/all-MiniLM-L6-v2 config.json vocab.txt model.safetensors --local-dir build/models/minilm
pixi run -e ai-export hf download Qwen/Qwen3-0.6B --local-dir build/models/qwen3-0.6b
```

## Export (Python, once per model and device)

`<device>` is `cpu` or `gpu`. A MEF only runs on the device kind it was
exported for, so the GPU export runs on the machine with that GPU.

```bash
pixi run -e ai-export python -I research/max-spike/export_minilm.py build/models/minilm build/out/minilm <device>
pixi run -e ai-export python -I research/max-spike/export_qwen3.py build/models/qwen3-0.6b build/out/qwen3-<device> <device>
```

## Build and run (Mojo, no Python)

Run the binaries inside `pixi run -e ai`: it sets `MODULAR_HOME`, without
which the runtime fails with "unable to locate compiler_rt".

```bash
pixi run -e ai bash -c 'mojo build -I research/max-spike research/max-spike/run_minilm.mojo -o build/run_minilm -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lmax'
pixi run -e ai bash -c 'mojo build -I research/max-spike research/max-spike/run_qwen3.mojo -o build/run_qwen3 -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lmax'
pixi run -e ai build/run_minilm build/out/minilm build/models/minilm/model.safetensors <device>
pixi run -e ai bash -c 'build/run_qwen3 build/out/qwen3-<device> build/models/qwen3-0.6b/model.safetensors build/out/qwen3-<device>/qwen3-*.mef <device>'
```

Each run fails unless its output matches the Python reference.

## Gotchas

- On macOS the GPU export needs Apple's Metal Toolchain:
  `xcodebuild -downloadComponent MetalToolchain` (839 MB).
- MAX's BERT graph returns the token sum, not the mean, so `run_minilm`
  compares direction (cosine) and prints the scale.
- Qwen3 decode on a Mac GPU stops with an error on purpose: libmax cannot
  lend Metal memory in place. It should on CUDA, but that is not checked yet
  (see ADR-0012).
