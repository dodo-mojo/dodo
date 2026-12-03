"""Generate text with Qwen3-0.6B from Mojo through the MAX C API, with no Python.

    ./run_qwen3 <out_dir> <model.safetensors> <qwen3.mef> [cpu|gpu]

Reads prompt.txt and reference.txt from export_qwen3.py. MAX's graph runs
one forward pass; this file owns everything around it, the way dodo will:
the weights, the paged KV cache, the per-step metadata the attention
kernels read, and greedy sampling (argmax).

The CPU graph runs in float32, so the bf16 weights are cast here. The GPU
graph runs in bfloat16 and takes the weights as they are in the file.
"""

from std.ffi import external_call
from std.sys import argv
from std.time import perf_counter_ns

from max.gpu.host import DeviceBuffer, DeviceContext
from nn.attention.gpu.mha_decode_partition_heuristic import (
    mha_decoding_num_partitions,
)

from maxc import (
    M_ACCELERATOR,
    M_BFLOAT16,
    M_FLOAT32,
    M_HOST,
    M_INT64,
    M_UINT32,
    M_UINT8,
    Status,
    borrow_input,
    init_model,
    is_on_host,
    load_mef,
    load_safetensors,
    new_context,
    new_device,
    new_tensor_spec,
    new_weights_registry,
    resident_bytes,
    safetensor_names,
    safetensor_num_bytes,
)

comptime CAST_WIDTH = 16

# Fixed by the exported graph (see weights.txt and inputs.txt).
comptime LAYERS = 28
comptime KV_HEADS = 8
comptime HEAD_DIM = 128
comptime PAGE_SIZE = 128
comptime VOCAB = 151936
comptime SIGNAL_BYTES = 294387728
comptime PACKED_PAGE_STRIDE = -1

# One sequence, two pages of 128 tokens. Page 0 is left unused, as MAX's
# own allocator does; the sequence's lookup table row names pages 1 and 2.
comptime PAGES = 3
comptime PAGES_PER_SEQUENCE = 2
comptime MAX_TOKENS = PAGES_PER_SEQUENCE * PAGE_SIZE
comptime TIMED_TOKENS = 64


def ms_since(start: Int) -> Float64:
    return Float64(perf_counter_ns() - start) / 1e6


def read_ids(path: String) raises -> List[Int64]:
    var ids = List[Int64]()
    for line in open(path, "r").read().splitlines():
        if line.strip().byte_length() > 0:
            ids.append(Int64(atol(line)))
    return ids^


def graph_weight_name(hf_name: String) -> String:
    """MAX's Qwen3 graph drops the `model.` prefix Hugging Face uses."""
    var prefix = "model."
    if hf_name.startswith(prefix):
        return String(hf_name[byte = prefix.byte_length() :])
    return hf_name


def bf16_to_f32(
    source: Pointer[BFloat16, ImmutAnyOrigin], count: Int
) -> List[Float32]:
    var result = List[Float32](length=count, fill=0)
    var target = result.unsafe_ptr()
    var index = 0
    while index + CAST_WIDTH <= count:
        var chunk = source.unsafe_load[width=CAST_WIDTH](index)
        target.unsafe_store(index, chunk.cast[DType.float32]())
        index += CAST_WIDTH
    while index < count:
        target.unsafe_store(
            index, source.unsafe_load(index).cast[DType.float32]()
        )
        index += 1
    return result^


struct Weights(Movable):
    """The graph's weights, by graph name. MAX only borrows them.

    With `cast_to_f32` the bf16 file data is cast into lists owned here and
    the file is closed. Without it the registry points into the loaded file,
    which stays open until this is destroyed.
    """

    var names: List[String]
    var data: List[Int]
    var cast_tensors: List[List[Float32]]
    var safetensors: Int

    def __init__(
        out self, mut path: String, host: Int, cast_to_f32: Bool, status: Status
    ) raises:
        self.names = List[String]()
        self.data = List[Int]()
        self.cast_tensors = List[List[Float32]]()
        self.safetensors = load_safetensors(path, host, status)
        for hf_name in safetensor_names(self.safetensors):
            # The output layer is tied to the embeddings.
            if hf_name == "lm_head.weight":
                continue
            var name = hf_name
            var dtype = external_call["M_getSafetensorDtype", Int32](
                self.safetensors, name.as_c_string_span(), status.handle
            )
            status.check("dtype of " + name)
            if Int(dtype) != M_BFLOAT16:
                raise Error("expected bf16 weights, " + name + " is not")
            var source = external_call[
                "M_getSafetensorData", Pointer[BFloat16, ImmutAnyOrigin]
            ](self.safetensors, name.as_c_string_span(), status.handle)
            status.check("data of " + name)
            if cast_to_f32:
                var count = (
                    safetensor_num_bytes(self.safetensors, name, status) // 2
                )
                var tensor = bf16_to_f32(source, count)
                # Moving the list keeps its heap buffer, so this stays valid.
                self.data.append(Int(tensor.unsafe_ptr()))
                self.cast_tensors.append(tensor^)
            else:
                self.data.append(Int(source))
            self.names.append(graph_weight_name(hf_name))
        if cast_to_f32:
            external_call["M_freeSafetensors", NoneType](self.safetensors)
            self.safetensors = 0

    def __deinit__(deinit self):
        if self.safetensors != 0:
            external_call["M_freeSafetensors", NoneType](self.safetensors)

    def registry(mut self, status: Status) raises -> Int:
        return new_weights_registry(self.names, self.data, status)


struct Inputs:
    """One step's input map, filled by input number."""

    var map: Int

    def __init__(out self, context: Int):
        self.map = external_call["M_newAsyncTensorMap", Int](context)

    def __deinit__(deinit self):
        external_call["M_freeAsyncTensorMap", NoneType](self.map)

    def set(
        mut self,
        index: Int,
        data: Int,
        var shape: List[Int64],
        m_dtype: Int,
        device: Int,
        status: Status,
    ) raises:
        var name = "input" + String(index)
        var spec = new_tensor_spec(shape, m_dtype, name, device)
        borrow_input(self.map, data, spec, status)
        external_call["M_freeTensorSpec", NoneType](spec)


def kv_shape() -> List[Int64]:
    return [PAGES, 2, LAYERS, PAGE_SIZE, KV_HEADS, HEAD_DIM]


struct Sequence(Movable):
    """One sequence's paged KV cache, on the model's device.

    The graph writes the cache in place, so it must be lent, never copied.
    MAX lends host memory to a CPU graph in place, but copies it for a GPU
    graph, and its C API cannot allocate device memory. So on the GPU the
    cache comes from Mojo's own GPU API, which MAX should lend in place on
    CUDA (not checked on CUDA yet; decode matching Python would prove it). The signal buffer belongs to
    the model; with one sequence it simply lives here.
    """

    var host_kv: List[UInt8]
    var host_signals: List[UInt8]
    var device_buffers: List[DeviceBuffer[DType.uint8]]
    var kv_data: Int
    var signal_data: Int
    var page_table: List[UInt32]
    var cached: Int

    def __init__(out self, on_gpu: Bool, kv_dtype: Int) raises:
        var elements = PAGES * 2 * LAYERS * PAGE_SIZE * KV_HEADS * HEAD_DIM
        var kv_bytes = elements * 4
        if kv_dtype == M_BFLOAT16:
            kv_bytes = elements * 2
        self.host_kv = List[UInt8]()
        self.host_signals = List[UInt8]()
        self.device_buffers = List[DeviceBuffer[DType.uint8]]()
        if on_gpu:
            var gpu = DeviceContext()
            # libmax spots device pointers through the CUDA driver only. On
            # Metal it takes them for host memory and crashes copying them.
            if gpu.api() == "metal":
                raise Error(
                    "MAX cannot lend a Metal buffer in place; decode needs CUDA"
                )
            self.device_buffers.append(
                gpu.enqueue_create_buffer[DType.uint8](kv_bytes)
            )
            self.device_buffers.append(
                gpu.enqueue_create_buffer[DType.uint8](SIGNAL_BYTES)
            )
            for index in range(len(self.device_buffers)):
                self.device_buffers[index].enqueue_fill(0)
            gpu.synchronize()
            self.kv_data = Int(self.device_buffers[0].unsafe_ptr())
            self.signal_data = Int(self.device_buffers[1].unsafe_ptr())
        else:
            self.host_kv = List[UInt8](length=kv_bytes, fill=0)
            self.host_signals = List[UInt8](length=SIGNAL_BYTES, fill=0)
            self.kv_data = Int(self.host_kv.unsafe_ptr())
            self.signal_data = Int(self.host_signals.unsafe_ptr())
        self.page_table = List[UInt32]()
        for page in range(PAGES_PER_SEQUENCE):
            self.page_table.append(UInt32(page + 1))
        self.cached = 0


def argmax(logits: Pointer[Float32, ImmutAnyOrigin], count: Int) -> Int64:
    var best = 0
    for index in range(1, count):
        if logits[unsafe_offset=index] > logits[unsafe_offset=best]:
            best = index
    return Int64(best)


struct StepInputs(Movable):
    """The small inputs of one forward step.

    They are lent to libmax by address and read while the step runs, so
    the caller keeps this alive until execute returns.
    """

    var row_offsets: List[UInt32]
    var return_n_logits: List[Int64]
    var cache_lengths: List[UInt32]
    var max_prompt_length: List[UInt32]
    var max_cache_length: List[UInt32]
    var page_stride: List[Int64]
    var dispatch: List[Int64]

    def __init__(out self, cached: Int, count: Int, partitions: Int):
        var total = cached + count
        self.row_offsets = [0, UInt32(count)]
        self.return_n_logits = [1]
        self.cache_lengths = [UInt32(cached)]
        self.max_prompt_length = [UInt32(count)]
        self.max_cache_length = [UInt32(total)]
        self.page_stride = [PACKED_PAGE_STRIDE]
        # Batch size, widest prompt, attention partitions, longest cache.
        self.dispatch = [1, Int64(count), Int64(partitions), Int64(total)]


struct Runner(Movable):
    """The model, the devices it runs on, and the dtype of its KV cache."""

    var context: Int
    var model: Int
    var host: Int
    var device: Int
    var kv_dtype: Int
    var gpu: Optional[DeviceContext]

    def __init__(
        out self,
        context: Int,
        model: Int,
        host: Int,
        device: Int,
        kv_dtype: Int,
        on_gpu: Bool,
    ) raises:
        self.context = context
        self.model = model
        self.host = host
        self.device = device
        self.kv_dtype = kv_dtype
        self.gpu = None
        if on_gpu:
            self.gpu = DeviceContext()

    def attention_partitions(self, total: Int) raises -> Int:
        """How many parts the GPU attention splits the cache into.

        Uses MAX's own rule, as its Python pipeline does; the CPU uses one.
        """
        if not self.gpu:
            return 1
        return mha_decoding_num_partitions(1, total, KV_HEADS, self.gpu.value())

    def forward(
        self, mut sequence: Sequence, tokens: List[Int64], status: Status
    ) raises -> Int64:
        """Runs the graph on `tokens`, appends them to the cache, returns the next id.
        """
        var count = len(tokens)
        var total = sequence.cached + count
        if total > MAX_TOKENS:
            raise Error("sequence is longer than its pages")

        var partitions = self.attention_partitions(total)
        var step = StepInputs(sequence.cached, count, partitions)

        # Inputs 0, 1 and 3 to 6 live on the model's device; the rest on the host.
        var device = self.device
        var host = self.host
        var inputs = Inputs(self.context)
        inputs.set(
            0, Int(tokens.unsafe_ptr()), [Int64(count)], M_INT64, device, status
        )
        inputs.set(
            1, Int(step.row_offsets.unsafe_ptr()), [2], M_UINT32, device, status
        )
        inputs.set(
            2,
            Int(step.return_n_logits.unsafe_ptr()),
            [1],
            M_INT64,
            host,
            status,
        )
        inputs.set(
            3, sequence.signal_data, [SIGNAL_BYTES], M_UINT8, device, status
        )
        inputs.set(
            4, sequence.kv_data, kv_shape(), self.kv_dtype, device, status
        )
        inputs.set(
            5,
            Int(step.cache_lengths.unsafe_ptr()),
            [1],
            M_UINT32,
            device,
            status,
        )
        var page_table = Int(sequence.page_table.unsafe_ptr())
        inputs.set(
            6, page_table, [1, PAGES_PER_SEQUENCE], M_UINT32, device, status
        )
        inputs.set(
            7,
            Int(step.max_prompt_length.unsafe_ptr()),
            [1],
            M_UINT32,
            host,
            status,
        )
        inputs.set(
            8,
            Int(step.max_cache_length.unsafe_ptr()),
            [1],
            M_UINT32,
            host,
            status,
        )
        inputs.set(
            9, Int(step.page_stride.unsafe_ptr()), [1], M_INT64, host, status
        )
        inputs.set(
            10, Int(step.dispatch.unsafe_ptr()), [4], M_INT64, host, status
        )

        var outputs = external_call["M_executeModelSync", Int](
            self.context, self.model, inputs.map, status.handle
        )
        status.check("execute")
        # libmax read these during execute; only now may they be freed.
        _ = step^
        _ = inputs^
        var output_name = String("output0")
        var logits = external_call["M_getTensorByNameFrom", Int](
            outputs, output_name.as_c_string_span(), status.handle
        )
        status.check("get logits")
        var on_host = logits
        if not is_on_host(logits):
            on_host = external_call["M_copyTensorToDevice", Int](
                logits, self.host, status.handle
            )
            status.check("copy logits to host")
        if external_call["M_getTensorNumElements", Int](on_host) != VOCAB:
            raise Error("expected one row of logits")
        var data = external_call[
            "M_getTensorData", Pointer[Float32, ImmutAnyOrigin]
        ](on_host)
        var next_id = argmax(data, VOCAB)
        if on_host != logits:
            external_call["M_freeTensor", NoneType](on_host)
        external_call["M_freeTensor", NoneType](logits)
        external_call["M_freeAsyncTensorMap", NoneType](outputs)
        sequence.cached = total
        return next_id


def main() raises:
    var args = argv()
    var out_dir = String(args[1])
    var weights_path = String(args[2])
    var mef_path = String(args[3])
    var device_name = String("cpu")
    if len(args) > 4:
        device_name = String(args[4])
    var on_gpu = device_name == "gpu"

    var status = Status()
    var host = new_device(M_HOST, status)
    var devices = List[Int]()
    devices.append(host)
    var device = host
    var kv_dtype = M_FLOAT32
    if on_gpu:
        device = new_device(M_ACCELERATOR, status)
        devices.append(device)
        kv_dtype = M_BFLOAT16
    var context = new_context(devices, status)

    var started = perf_counter_ns()
    var weights = Weights(weights_path, host, not on_gpu, status)
    var registry = weights.registry(status)
    var weights_ms = ms_since(started)

    started = perf_counter_ns()
    var compiled = load_mef(context, mef_path, status)
    var model = init_model(context, compiled, registry, status)
    var model_ms = ms_since(started)

    var runner = Runner(context, model, host, device, kv_dtype, on_gpu)
    var prompt = read_ids(out_dir + "/prompt.txt")
    var reference = read_ids(out_dir + "/reference.txt")
    if len(reference) == 0:
        raise Error("reference.txt is empty")
    if len(reference) > TIMED_TOKENS:
        raise Error("reference.txt is longer than the generated text")
    var sequence = Sequence(on_gpu, kv_dtype)

    started = perf_counter_ns()
    var next_id = runner.forward(sequence, prompt, status)
    var prefill_ms = ms_since(started)

    var generated = List[Int64]()
    generated.append(next_id)
    started = perf_counter_ns()
    while len(generated) < TIMED_TOKENS:
        var step: List[Int64] = [next_id]
        next_id = runner.forward(sequence, step, status)
        generated.append(next_id)
    var decode_ms = ms_since(started) / Float64(TIMED_TOKENS - 1)

    var matches = True
    var first = String()
    for index in range(len(reference)):
        first += String(generated[index]) + " "
        if generated[index] != reference[index]:
            matches = False

    print(
        "device:",
        device_name,
        "| prompt ids:",
        len(prompt),
        "| matches Python:",
        matches,
    )
    print("first ids:", first)
    print("weights load ms:", weights_ms, "(", len(weights.names), "tensors )")
    print("mef load + init ms:", model_ms)
    print("prefill ms:", prefill_ms, "for", len(prompt), "tokens")
    print("decode ms per token:", decode_ms, "over", TIMED_TOKENS - 1, "tokens")
    print("peak rss MB:", Float64(resident_bytes()) / 1e6)
    if not matches:
        raise Error("generated ids differ from Python MAX")
    # The registry borrows the weights by address, so they live until the end.
    _ = weights^
