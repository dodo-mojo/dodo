# 0012: Models run through native Mojo, never Python

Date: 2026-12-02

## Context

v1 now holds `dodo.ai`: loading a model once and serving it from handlers,
with a batching queue shared by the workers (design §5). Something has to
load the weights and run the model. MAX can be driven from its Python API
or from Mojo. Python on the request path brings the interpreter, its lock
and a copy at the boundary into every call. MAX is not in the pixi
environment yet, and what MAX 26.7 lets Mojo do (build a graph, load
weights, run it on CPU and GPU) is not checked yet.

## Decision

`dodo.ai` runs models only through APIs callable from Mojo. No Python runs
on the request path. The first step is a spike that adds MAX to the
environment and checks, on macOS arm64 and on the RTX 5070, what MAX 26.7
offers from Mojo for loading and running a model. Where MAX has no Mojo
API for a piece we need, dodo writes that piece in Mojo on top of
`max.gpu` and MAX kernels, rather than calling Python.

## Other options

- MAX's Python API through `std.python`: works sooner and covers more
  models, but holds the interpreter lock and copies data at the boundary.
- Spike first, then choose: kept as the first step, with the choice fixed
  now so the spike only answers how, not whether.

## Result

- No interpreter, lock or boundary copy per request; tensors stay in one
  language from the request to the GPU.
- Fewer models work out of the box, and pieces MAX lacks in Mojo become
  our code to write and test.
- If the spike finds a gap too large to fill for v1, this ADR is revisited
  before `dodo.ai` is built.
