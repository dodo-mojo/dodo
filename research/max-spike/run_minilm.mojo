"""Run all-MiniLM-L6-v2 from Mojo through the MAX C API, with no Python.

    ./run_minilm <out_dir> <model.safetensors> [cpu|gpu]

Reads <out_dir>/minilm-<device>.mef, tokens.txt and reference.txt from
export_minilm.py, loads the Hugging Face weights as they are, checks the
embedding against the NumPy reference and prints the timings.
"""

from std.ffi import external_call
from std.math import sqrt
from std.sys import argv
from std.time import perf_counter_ns

from maxc import (
    M_ACCELERATOR,
    M_FLOAT32,
    M_HOST,
    M_INT64,
    Status,
    init_model,
    is_on_host,
    load_mef,
    load_safetensors,
    new_context,
    new_device,
    new_tensor_spec,
    new_weights_registry,
    resident_bytes,
    safetensor_data,
    safetensor_names,
)

comptime RUNS = 200
comptime MIN_COSINE = 0.9999


def ms_since(start: Int) -> Float64:
    return Float64(perf_counter_ns() - start) / 1e6


def read_numbers(path: String) raises -> List[Float64]:
    var numbers = List[Float64]()
    for line in open(path, "r").read().splitlines():
        if line.strip().byte_length() > 0:
            numbers.append(atof(line))
    return numbers^


def graph_weight_name(hf_name: String) -> String:
    """MAX's BERT names a layer norm `layer_norm`; Hugging Face says `LayerNorm`.
    """
    return hf_name.replace(".LayerNorm.", ".layer_norm.")


def is_unused_weight(hf_name: String) -> Bool:
    if hf_name.startswith("pooler."):
        return True
    return hf_name.endswith(".position_ids")


def run_once(
    context: Int,
    model: Int,
    host: Int,
    ids_spec: Int,
    mask_spec: Int,
    ids: List[Int64],
    mask: List[Float32],
    status: Status,
) raises -> List[Float32]:
    var inputs = external_call["M_newAsyncTensorMap", Int](context)
    external_call["M_borrowTensorInto", NoneType](
        inputs, ids.unsafe_ptr(), ids_spec, status.handle
    )
    status.check("borrow input ids")
    external_call["M_borrowTensorInto", NoneType](
        inputs, mask.unsafe_ptr(), mask_spec, status.handle
    )
    status.check("borrow attention mask")
    var outputs = external_call["M_executeModelSync", Int](
        context, model, inputs, status.handle
    )
    status.check("execute")
    var output_name = String("output0")
    var tensor = external_call["M_getTensorByNameFrom", Int](
        outputs, output_name.as_c_string_span(), status.handle
    )
    status.check("get output")
    var on_host = tensor
    if not is_on_host(tensor):
        on_host = external_call["M_copyTensorToDevice", Int](
            tensor, host, status.handle
        )
        status.check("copy output to host")
    var count = external_call["M_getTensorNumElements", Int](on_host)
    var data = external_call[
        "M_getTensorData", Pointer[Float32, ImmutAnyOrigin]
    ](on_host)
    var embedding = List[Float32](capacity=count)
    for index in range(count):
        embedding.append(data[unsafe_offset=index])
    if on_host != tensor:
        external_call["M_freeTensor", NoneType](on_host)
    external_call["M_freeTensor", NoneType](tensor)
    external_call["M_freeAsyncTensorMap", NoneType](outputs)
    external_call["M_freeAsyncTensorMap", NoneType](inputs)
    return embedding^


def main() raises:
    var args = argv()
    var out_dir = String(args[1])
    var weights_path = String(args[2])
    var device_name = String("cpu")
    if len(args) > 3:
        device_name = String(args[3])
    var mef_path = out_dir + "/minilm-" + device_name + ".mef"

    var rss_start = resident_bytes()
    var status = Status()
    var host = new_device(M_HOST, status)
    var devices = List[Int]()
    devices.append(host)
    # The graph takes its inputs on the device it was compiled for. Host
    # data borrowed with a GPU spec is copied over for each run.
    var input_device = host
    if device_name == "gpu":
        input_device = new_device(M_ACCELERATOR, status)
        devices.append(input_device)

    var started = perf_counter_ns()
    var context = new_context(devices, status)
    var context_ms = ms_since(started)

    started = perf_counter_ns()
    var safetensors = load_safetensors(weights_path, host, status)
    var names = List[String]()
    var data = List[Int]()
    for hf_name in safetensor_names(safetensors):
        if is_unused_weight(hf_name):
            continue
        var name = hf_name
        data.append(safetensor_data(safetensors, name, status))
        names.append(graph_weight_name(hf_name))
    var registry = new_weights_registry(names, data, status)
    var weights_ms = ms_since(started)

    started = perf_counter_ns()
    var compiled = load_mef(context, mef_path, status)
    var mef_ms = ms_since(started)

    started = perf_counter_ns()
    var model = init_model(context, compiled, registry, status)
    var init_ms = ms_since(started)

    var ids = List[Int64]()
    var mask = List[Float32]()
    for token in read_numbers(out_dir + "/tokens.txt"):
        ids.append(Int64(Int(token)))
        mask.append(1.0)
    var shape: List[Int64] = [1, Int64(len(ids))]
    var ids_name = String("input0")
    var mask_name = String("input1")
    var ids_spec = new_tensor_spec(shape, M_INT64, ids_name, input_device)
    var mask_spec = new_tensor_spec(shape, M_FLOAT32, mask_name, input_device)

    started = perf_counter_ns()
    var embedding = run_once(
        context, model, host, ids_spec, mask_spec, ids, mask, status
    )
    var first_ms = ms_since(started)

    started = perf_counter_ns()
    for _ in range(RUNS):
        embedding = run_once(
            context, model, host, ids_spec, mask_spec, ids, mask, status
        )
    var per_run_ms = ms_since(started) / Float64(RUNS)

    # MAX's BERT graph returns the token sum, not the mean (Python MAX
    # gives the same numbers), so compare direction and report the scale.
    var reference = read_numbers(out_dir + "/reference.txt")
    if len(reference) == 0:
        raise Error("reference.txt is empty")
    if len(reference) != len(embedding):
        raise Error(
            "embedding has "
            + String(len(embedding))
            + " numbers, the reference "
            + String(len(reference))
        )
    var dot = 0.0
    var norm_a = 0.0
    var norm_b = 0.0
    for index in range(len(reference)):
        var a = Float64(embedding[index])
        var b = reference[index]
        dot += a * b
        norm_a += a * a
        norm_b += b * b
    var cosine = dot / (sqrt(norm_a) * sqrt(norm_b))
    var scale = sqrt(norm_a) / sqrt(norm_b)

    print(
        "device:", device_name, "| tokens:", len(ids), "| dims:", len(embedding)
    )
    print("cosine vs numpy:", cosine, "| scale vs numpy:", scale)
    print("context ms:", context_ms)
    print("weights ms:", weights_ms, "(", len(names), "tensors )")
    print("mef load ms:", mef_ms)
    print("init ms:", init_ms)
    print("first run ms:", first_ms)
    print("per run ms:", per_run_ms, "over", RUNS, "runs")
    print(
        "peak rss MB:",
        Float64(resident_bytes()) / 1e6,
        "(start",
        Float64(rss_start) / 1e6,
        ")",
    )
    # Written as "not at least" so a NaN cosine fails too.
    if not cosine >= MIN_COSINE:
        raise Error("embedding does not match the NumPy reference")
    # The registry borrows these by address, so they live until the end.
    _ = names^
    _ = data^
