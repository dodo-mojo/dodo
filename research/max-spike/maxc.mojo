"""Thin calls into the MAX C API (libmax), enough for the spike.

Handles are plain Ints holding the C pointers. Build with libmax linked:
see README.md.
"""

from std.ffi import external_call, c_char
from std.sys import CompilationTarget

comptime M_HOST = 0
comptime M_ACCELERATOR = 1
comptime M_UINT8 = (3 << 1) | (1 << 7)
comptime M_UINT32 = (5 << 1) | (1 << 7)
comptime M_INT64 = (6 << 1) | (1 << 7) | 1
comptime M_BFLOAT16 = 16 | (1 << 6)
comptime M_FLOAT32 = 17 | (1 << 6)


struct Status:
    """One `M_Status`, checked after every call that takes it."""

    var handle: Int

    def __init__(out self):
        self.handle = external_call["M_newStatus", Int]()

    def __deinit__(deinit self):
        external_call["M_freeStatus", NoneType](self.handle)

    def check(self, what: String) raises:
        var failed = external_call["M_isError", Int32](self.handle)
        if failed == 0:
            return
        var message = external_call[
            "M_getError", Pointer[c_char, ImmutAnyOrigin]
        ](self.handle)
        raise Error(what + ": " + String(unsafe_from_utf8_ptr=message))


def new_device(kind: Int, status: Status) raises -> Int:
    var device = external_call["M_newDevice", Int](
        Int32(kind), Int32(0), status.handle
    )
    status.check("new device")
    return device


def new_context(devices: List[Int], status: Status) raises -> Int:
    var config = external_call["M_newRuntimeConfig", Int]()
    for device in devices:
        external_call["M_runtimeConfigAddDevice", NoneType](config, device)
    var context = external_call["M_newRuntimeContext", Int](
        config, status.handle
    )
    status.check("new runtime context")
    external_call["M_freeRuntimeConfig", NoneType](config)
    return context


def load_mef(context: Int, mut path: String, status: Status) raises -> Int:
    """Loads a compiled graph from a MEF file. Returns the compiled model."""
    var compile_config = external_call["M_newCompileConfig", Int]()
    external_call["M_setModelPath", NoneType](
        compile_config, path.as_c_string_span()
    )
    var compiled = external_call["M_compileModelSync", Int](
        context, Pointer(to=compile_config), status.handle
    )
    status.check("load MEF " + path)
    return compiled


def init_model(
    context: Int, compiled: Int, registry: Int, status: Status
) raises -> Int:
    var model = external_call["M_initModel", Int](
        context, compiled, registry, status.handle
    )
    status.check("init model")
    external_call["M_waitForModel", NoneType](model, status.handle)
    status.check("wait for model")
    return model


def load_safetensors(
    mut path: String, device: Int, status: Status
) raises -> Int:
    var c_path = path.as_c_string_span().ptr()
    var safetensors = external_call["M_loadSafetensors", Int](
        Pointer(to=c_path), 1, device, status.handle
    )
    status.check("load safetensors " + path)
    return safetensors


def safetensor_names(safetensors: Int) -> List[String]:
    var names = List[String]()
    var count = external_call["M_getSafetensorCount", Int](safetensors)
    for index in range(count):
        var name = external_call[
            "M_getSafetensorName", Pointer[c_char, ImmutAnyOrigin]
        ](safetensors, index)
        names.append(String(unsafe_from_utf8_ptr=name))
    return names^


def safetensor_data(
    safetensors: Int, mut name: String, status: Status
) raises -> Int:
    var data = external_call["M_getSafetensorData", Int](
        safetensors, name.as_c_string_span(), status.handle
    )
    status.check("safetensor data " + name)
    return data


def safetensor_num_bytes(
    safetensors: Int, mut name: String, status: Status
) raises -> Int:
    var size = external_call["M_getSafetensorNumBytes", Int](
        safetensors, name.as_c_string_span(), status.handle
    )
    status.check("safetensor size " + name)
    return size


def new_weights_registry(
    mut names: List[String], data: List[Int], status: Status
) raises -> Int:
    """Maps graph weight names to data that stays owned by the caller."""
    var c_names = List[Int]()
    for index in range(len(names)):
        c_names.append(Int(names[index].as_c_string_span().ptr()))
    var registry = external_call["M_newWeightsRegistry", Int](
        c_names.unsafe_ptr(), data.unsafe_ptr(), len(names), status.handle
    )
    status.check("new weights registry")
    return registry


def new_tensor_spec(
    shape: List[Int64], dtype: Int, mut name: String, device: Int
) -> Int:
    return external_call["M_newTensorSpec", Int](
        shape.unsafe_ptr(),
        Int64(len(shape)),
        Int32(dtype),
        name.as_c_string_span(),
        device,
    )


def borrow_input(inputs: Int, data: Int, spec: Int, status: Status) raises:
    """Lends host memory to the model as one input; nothing is copied on the CPU.
    """
    external_call["M_borrowTensorInto", NoneType](
        inputs, data, spec, status.handle
    )
    status.check("borrow input")


def is_on_host(tensor: Int) -> Bool:
    """Whether a tensor's data lives in host memory."""
    var device = external_call["M_getTensorDevice", Int](tensor)
    var on_host = external_call["M_isHostDevice", Int32](device) != 0
    external_call["M_freeDevice", NoneType](device)
    return on_host


def resident_bytes() -> Int:
    """Peak resident memory of this process, from getrusage."""
    var usage = List[Int64](length=32, fill=0)
    _ = external_call["getrusage", Int32](Int32(0), usage.unsafe_ptr())
    var peak = Int(usage[4])
    if CompilationTarget.is_linux():
        return peak * 1024
    return peak
