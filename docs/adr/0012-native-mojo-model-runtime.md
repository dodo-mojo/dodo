# 0012: Models run through native Mojo, never Python

Date: 2026-12-02, spike findings 2026-12-03

## Context

v1 now holds `dodo_ai`: loading a model once and serving it from handlers,
with a batching queue shared by the workers (design §5). Something has to
load the weights and run the model. MAX can be driven from its Python API
or from Mojo. Python on the request path brings the interpreter, its lock
and a copy at the boundary into every call.

## Decision

`dodo_ai` runs models only through APIs callable from Mojo. No Python runs
on the request path. Where MAX has no Mojo API for a piece we need, dodo
writes that piece in Mojo on top of `max.gpu` and MAX kernels, rather than
calling Python.

The spike (`research/max-spike/`, how to run it in its README) settled how:

1. **MAX's C API plus MEF files.** MAX 26.7 has no Mojo API for graphs or
   the engine. Mojo calls the engine's C API (`libmax`, headers in
   `include/max/c/`) through `external_call`. A model's graph is built and
   compiled once by MAX's Python API (`max.pipelines`) and exported to a
   MEF file. The app loads the MEF (`M_setModelPath`, `M_compileModelSync`,
   no compile at load) and runs it (`M_executeModelSync`).
2. **Weights stay in the Hugging Face file.** The app maps
   `model.safetensors` (`M_loadSafetensors`) and lends each tensor to the
   graph by name (`M_newWeightsRegistry`), with dodo's renames (Qwen3 drops
   `model.`, BERT says `layer_norm` for `LayerNorm`) and casts (bf16 to f32
   for a CPU graph).
3. **Two pixi environments.** `ai` adds `max-core`: the runtime, the C API,
   the MAX kernels and `max.gpu`, with no Python packages. Apps run in it.
   `ai-export` adds `max-serve` (MAX's Python API and model architectures)
   and is used only to export MEFs. It has its own solve group, since
   sharing one changed the default env's Python. The default env has no MAX.
4. **dodo owns everything around the forward pass.** For an LLM, MAX's
   graph is one forward step. dodo writes in Mojo: the paged KV cache and
   its page table, the per-step inputs the attention kernels read (cache
   lengths, max lengths, dispatch metadata, the packed page stride `-1`;
   the GPU partition count comes from MAX's own rule,
   `mha_decoding_num_partitions`, which Mojo imports from `nn`),
   sampling (argmax so far), and tokenizers (the spike took token ids from
   Python). The graph's inputs are MAX internals that can change between
   releases, so the exporter records them and the loader checks them.
5. **Packaging.** Mojo has no namespace packages, so code in another conda
   package cannot live under `dodo`. AI code ships as three top-level
   packages next to `dodo/`: `dodo_ai`, `dodo_gpu` and `dodo_vision`, in
   one conda package `dodo-ai` that depends on `dodo` and `max-core`. The
   recipes live in `packaging/dodo/` and `packaging/dodo-ai/` and go to
   modular-community as `recipes/dodo/` and `recipes/dodo-ai/` in one PR.

## Measured on macOS (Apple M5, 32 GB)

Every run checks its output against Python: MiniLM against a NumPy BERT
(cosine at least 0.9999; measured 0.9999999 on the CPU, 0.999999 on the
Apple GPU), Qwen3 token for token against Python MAX's greedy
output.

| Model | Device | Load | Per request | Peak memory |
|---|---|---|---|---|
| all-MiniLM-L6-v2, 8 tokens | CPU | 9 ms init | 1.4 ms | 112 MB |
| all-MiniLM-L6-v2, 8 tokens | Apple GPU | 66 ms init | 3.5 ms | 271 MB |
| Qwen3-0.6B, f32 | CPU | 0.2 s weights warm, 2.4 s cold; 70 to 320 ms MEF and init | 80 ms prefill (5 tokens), 32 to 42 ms per token | 4.0 GB |

Python MAX decodes the same Qwen3 graph at 40.5 ms per token on this Mac, so
native Mojo costs nothing over Python; the graph is the time.

Download sizes: `max-core` is 73 MB to download and 202 MB on disk on
macOS, so the `ai` env is 200 MB over the default one. The `ai-export` env
is 1.7 GB. Each Qwen3 graph also takes a 294 MB signal buffer, per model.

## Open

- **GPU decode needs in-place device memory.** The graph writes the KV
  cache in place. `M_borrowTensorInto` lends memory in place only when
  libmax sees it as device memory, which it checks through the CUDA driver
  (`cuPointerGetAttributes`); anything else is copied to the device first,
  and the writes are lost. The C API cannot allocate device memory. On the
  Mac GPU (Metal) a pointer from `M_copyTensorToDevice` is copied again, and
  one from Mojo's `DeviceContext` crashes libmax. So Qwen3 prefill works on
  the Mac GPU, decode does not, and `run_qwen3` stops with an error there.
  On CUDA, a `DeviceContext` buffer should be lent in place: not checked
  yet. If it fails, we ask Modular for a C API call that allocates or lends
  a device tensor.
- **RTX 5070 runs:** MiniLM and Qwen3 (bf16) on CUDA, with the numbers
  above. Not run yet.
- Not checked yet: sizes on linux-64; whether a MEF runs on another machine
  with the same device kind; whether modular-community accepts a recipe that
  depends on one added in the same PR.

## Other options

- MAX's Python API through `std.python`: works sooner and covers more
  models, but holds the interpreter lock and copies data at the boundary.
- Building graphs in Mojo: MAX 26.7 has no Mojo graph API, so this would
  mean writing every model from MAX kernels by hand.

## Result

- No interpreter, lock or boundary copy per request; tensors stay in one
  language from the request to the GPU. Measured: no slower than Python.
- Every model needs a Python export step per device, and dodo owns the KV
  cache, sampling, tokenizers and the graph's input layout per MAX release.
- If CUDA cannot lend the KV cache in place either, GPU decode waits on
  Modular, and this ADR is revisited before `dodo_ai` is built.
