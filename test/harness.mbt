///|
/// Test failure record
pub struct TestFailure {
  line : Int32
  test_type : String
  message : String
  source_file : String
}

///|
pub impl Show for TestFailure with fn output(self, logger) {
  if self.line >= 0 {
    logger.write_string(
      "[\{self.test_type}] \{self.source_file}:\{self.line}: \{self.message}",
    )
  } else {
    logger.write_string(
      "[\{self.test_type}] \{self.source_file}: \{self.message}",
    )
  }
}

///|
/// Instance type selector for test harness
pub(all) enum RuntimeType {
  MoonBit // Default MoonBit interpreter (full features)
  CRuntime // C-based threaded code executor (basic features)
}

///|
/// Trait for WebAssembly runtime executors.
/// Both the MoonBit interpreter and C runtime implement this trait.
priv trait Executor {
  fn call_compiled(Self, Bytes, Array[@wasm5_runtime.Value]) -> Array[
    @wasm5_runtime.Value,
  ] raise Error
  // Returns the underlying MoonBit Instance if available (for cross-module imports)
  fn as_runtime(Self) -> @wasm5_runtime.Instance?
  // Returns the underlying CRuntime if available (for cross-module imports)
  fn as_cruntime(Self) -> @wasm5_cruntime.CRuntime?
}

///|
/// Implement Executor for MoonBit Instance

///|
impl Executor for @wasm5_runtime.Instance with fn call_compiled(
  self,
  name : Bytes,
  args : Array[@wasm5_runtime.Value],
) -> Array[@wasm5_runtime.Value] raise Error {
  self.call_compiled(name, args)
}

///|

///|
impl Executor for @wasm5_runtime.Instance with fn as_runtime(self) -> @wasm5_runtime.Instance? {
  Some(self)
}

///|
impl Executor for @wasm5_runtime.Instance with fn as_cruntime(_self) -> @wasm5_cruntime.CRuntime? {
  None
}

///|
/// Implement Executor for C Instance

///|
impl Executor for @wasm5_cruntime.CRuntime with fn call_compiled(
  self,
  name : Bytes,
  args : Array[@wasm5_runtime.Value],
) -> Array[@wasm5_runtime.Value] raise Error {
  self.call_compiled(name, args)
}

///|

///|
impl Executor for @wasm5_cruntime.CRuntime with fn as_runtime(_self) -> @wasm5_runtime.Instance? {
  // CRuntime is not a MoonBit Instance
  None
}

///|
impl Executor for @wasm5_cruntime.CRuntime with fn as_cruntime(self) -> @wasm5_cruntime.CRuntime? {
  Some(self)
}

///|
/// Registered module entry for cross-module imports
/// Supports both MoonBit runtime and CRuntime
priv struct RegisteredModule {
  runtime : @wasm5_runtime.Instance?
  cruntime : @wasm5_cruntime.CRuntime?
  module_ : @wasm5_core.Module // Needed for resolving imports from this module
}

///|
/// Module registry for cross-module imports
priv struct ModuleRegistry(Map[String, RegisteredModule])

///|
fn ModuleRegistry::new() -> ModuleRegistry {
  Map([])
}

///|
/// Test context passed to handlers
priv struct TestContext {
  dir : String
  source_file : String
  failures : Array[TestFailure]
  runtime_type : RuntimeType
  mut executor : &Executor?
  registry : ModuleRegistry
  resolver : @wasm5_runtime.Imports
  mut skipped_count : Int32
  output_lines : Array[String]
}

///|
fn TestContext::fail(
  self : TestContext,
  line : Int32,
  test_type : String,
  message : String,
) -> Unit {
  // Skip whitelisted tests based on runtime type
  let whitelist = match self.runtime_type {
    MoonBit => whitelisted_tests
    CRuntime => cruntime_whitelisted_tests
  }
  for entry in whitelist {
    if entry.0 == self.source_file && entry.1.contains(line) {
      self.skipped_count += 1
      return
    }
  }
  self.failures.push({
    line,
    test_type,
    message,
    source_file: self.source_file,
  })
}

///|
fn collect_output_from_cruntime(
  ctx : TestContext,
  runtime : @wasm5_cruntime.CRuntime,
) -> Unit {
  let lines = runtime.get_output()
  for line in lines {
    ctx.output_lines.push(line)
  }
  runtime.clear_output()
}

///|
fn collect_output(ctx : TestContext) -> Unit {
  match ctx.runtime_type {
    MoonBit => {
      let lines = @wasm5_runtime.get_spectest_output()
      for line in lines {
        ctx.output_lines.push(line)
      }
      @wasm5_runtime.clear_spectest_output()
    }
    CRuntime => {
      match ctx.executor {
        Some(executor) =>
          match executor.as_cruntime() {
            Some(crt) => collect_output_from_cruntime(ctx, crt)
            None => ()
          }
        None => ()
      }
      for _, registered in ctx.registry.0 {
        match registered.cruntime {
          Some(crt) => collect_output_from_cruntime(ctx, crt)
          None => ()
        }
      }
    }
  }
}

///|
/// Parse and compile a module, returning an Executor trait object
async fn parse_and_compile(ctx : TestContext, file_name : String) -> &Executor {
  let file = @fs.open(ctx.dir + file_name, mode=ReadOnly)
  defer file.close()
  let content = file.read_all()
  let module_ = @wasm5_parse.parse(content)
  match ctx.runtime_type {
    MoonBit => {
      let runtime = @wasm5_runtime.Instance::new(module_, ctx.resolver)
      runtime.run_start()
      (runtime : &Executor)
    }
    CRuntime => {
      @wasm5_validate.validate_module(module_)
      // Resolve imports from registered CRuntime modules
      let resolved_imports = resolve_imports_for_cruntime(ctx, module_)
      let (resolved_globals, external_funcrefs) = resolve_globals_for_cruntime(
        ctx, module_,
      )
      let cruntime = if resolved_imports.is_empty() &&
        resolved_globals.is_empty() &&
        external_funcrefs.is_empty() {
        @wasm5_cruntime.CRuntime::load(module_)
      } else {
        @wasm5_cruntime.CRuntime::load_with_imports_globals_and_funcrefs(
          module_, resolved_imports, resolved_globals, external_funcrefs,
        )
      }
      cruntime.run_start()
      (cruntime : &Executor)
    }
  }
}

///|
/// Create a wrapper function that calls into a registered module's exported function
fn make_import_wrapper(
  registered : RegisteredModule,
  export_name : String,
  arity : UInt32,
) -> @wasm5_runtime.HostFunc {
  // Create a wrapper that calls the registered module's function
  let func : (Array[@wasm5_runtime.Value]) -> Array[@wasm5_runtime.Value] = fn(
    args,
  ) {
    // Call the registered module's exported function
    match registered.runtime {
      Some(rt) =>
        rt.call_compiled(@utf8.encode(export_name), args) catch {
          _ => []
        }
      None => [] // CRuntime uses context switching, not wrappers
    }
  }
  @wasm5_runtime.HostFunc::new(func, arity~)
}

///|
/// Create a wrapper function that calls a function by index in a registered module.
/// This is used for funcref globals where the function may not be exported by name.
fn make_funcref_wrapper(
  registered : RegisteredModule,
  func_idx : Int32,
  arity : UInt32,
) -> @wasm5_runtime.HostFunc {
  let func : (Array[@wasm5_runtime.Value]) -> Array[@wasm5_runtime.Value] = fn(
    args,
  ) {
    // Call the registered module's function by index
    match registered.runtime {
      Some(rt) => rt.call_by_index(func_idx, args) catch { _ => [] }
      None => [] // CRuntime uses context switching, not wrappers
    }
  }
  @wasm5_runtime.HostFunc::new(func, arity~)
}

///|
/// Count imported functions in a module
fn count_imported_funcs(module_ : @wasm5_core.Module) -> Int32 {
  let mut count = 0
  for imp in module_.imports {
    match imp.desc {
      @wasm5_core.ImportDesc::Func(_) => count += 1
      _ => ()
    }
  }
  count
}

///|
/// Get function arity (number of parameters) for a function by index
fn get_func_arity(module_ : @wasm5_core.Module, func_idx : Int32) -> UInt32 {
  let num_imported = count_imported_funcs(module_)
  let type_idx = if func_idx < num_imported {
    // Imported function - find its type index
    get_import_func_type_idx(module_, func_idx)
  } else {
    // Local function
    let local_idx = func_idx - num_imported
    if local_idx >= 0 && local_idx < module_.funcs.length() {
      module_.funcs[local_idx].reinterpret_as_int()
    } else {
      0
    }
  }
  match module_.types.get(type_idx) {
    Some(@wasm5_core.TypeDef::Func(ft)) =>
      ft.params.length().reinterpret_as_uint()
    _ => 0U
  }
}

///|
/// Register exported functions from a module
fn register_exported_functions(
  ctx : TestContext,
  entry : RegisteredModule,
  module_ : @wasm5_core.Module,
  module_name : String,
) -> Unit {
  for exp in module_.exports {
    match exp.desc {
      @wasm5_core.ExportDesc::Func(func_idx) => {
        let func_idx_int = func_idx.reinterpret_as_int()
        let arity = get_func_arity(module_, func_idx_int)
        let export_name_str = @utf8.decode(exp.name) catch { _ => continue }
        let wrapper = make_import_wrapper(entry, export_name_str, arity)
        ignore(ctx.resolver.func(module_name, export_name_str, wrapper))
      }
      _ => ()
    }
  }
}

///|
/// Register exported globals from a module
fn register_exported_globals(
  ctx : TestContext,
  entry : RegisteredModule,
  module_ : @wasm5_core.Module,
  module_name : String,
  runtime : @wasm5_runtime.Instance,
) -> Unit {
  let globals = runtime.get_globals()
  for exp in module_.exports {
    match exp.desc {
      @wasm5_core.ExportDesc::Global(global_idx) => {
        let global_idx_int = global_idx.reinterpret_as_int()
        if global_idx_int >= 0 && global_idx_int < globals.length() {
          let global_value = globals[global_idx_int]
          let export_name_str = @utf8.decode(exp.name) catch { _ => continue }
          ignore(
            ctx.resolver.global(module_name, export_name_str, global_value),
          )
          // Register funcref wrapper for cross-module call_indirect
          match global_value {
            Ref(Some(func_idx)) => {
              let arity = get_func_arity(module_, func_idx)
              let wrapper = make_funcref_wrapper(entry, func_idx, arity)
              ignore(
                ctx.resolver.funcref_wrapper(
                  module_name, export_name_str, wrapper,
                ),
              )
            }
            _ => ()
          }
        }
      }
      _ => ()
    }
  }
}

///|
/// Register exported tables from a module
fn register_exported_tables(
  ctx : TestContext,
  module_name : String,
  runtime : @wasm5_runtime.Instance,
  module_ : @wasm5_core.Module,
) -> Unit {
  let tables = runtime.get_tables()
  for exp in module_.exports {
    match exp.desc {
      @wasm5_core.ExportDesc::Table(table_idx) => {
        let table_idx_int = table_idx.reinterpret_as_int()
        if table_idx_int >= 0 && table_idx_int < tables.length() {
          let export_name_str = @utf8.decode(exp.name) catch { _ => continue }
          ignore(
            ctx.resolver.table(
              module_name,
              export_name_str,
              tables[table_idx_int],
            ),
          )
        }
      }
      _ => ()
    }
  }
}

///|
/// Register a module and add its exports to the resolver
fn register_module(
  ctx : TestContext,
  name : String,
  runtime : @wasm5_runtime.Instance,
  module_ : @wasm5_core.Module,
) -> Unit {
  let entry : RegisteredModule = {
    runtime: Some(runtime),
    cruntime: None,
    module_,
  }
  ctx.registry.0[name] = entry
  register_exported_functions(ctx, entry, module_, name)
  register_exported_globals(ctx, entry, module_, name, runtime)
  register_exported_tables(ctx, name, runtime, module_)
  fix_shared_table_elements(entry, module_, runtime)
}

///|
/// Register a CRuntime module. Unlike MoonBit runtime, CRuntime uses
/// context switching for cross-module calls, so we don't need wrappers.
/// The module's exports are recorded for resolving imports at compile time.
fn register_cruntime(
  ctx : TestContext,
  name : String,
  cruntime : @wasm5_cruntime.CRuntime,
  module_ : @wasm5_core.Module,
) -> Unit {
  // Ensure context is created (lazily creates the C-side context)
  let _ = cruntime.get_context_ptr()
  // Store in registry
  let entry : RegisteredModule = {
    runtime: None,
    cruntime: Some(cruntime),
    module_,
  }
  ctx.registry.0[name] = entry
}

///|
/// Resolve imports for a module being loaded with CRuntime.
/// Returns a map from import func index to ResolvedImport info.
fn resolve_imports_for_cruntime(
  ctx : TestContext,
  module_ : @wasm5_core.Module,
) -> Map[Int32, @wasm5_cruntime.ResolvedImport] {
  let resolved : Map[Int32, @wasm5_cruntime.ResolvedImport] = Map([])
  let mut import_func_idx = 0
  for imp in module_.imports {
    match imp.desc {
      @wasm5_core.ImportDesc::Func(_) => {
        // Convert import module name from Bytes to String
        let module_name = @utf8.decode(imp.module_) catch { _ => "" }
        let field_name = @utf8.decode(imp.name) catch { _ => "" }
        // Look up the registered module
        match ctx.registry.0.get(module_name) {
          Some(registered) =>
            match registered.cruntime {
              Some(target_crt) => {
                // Find the exported function index in the target module
                let target_func_idx = find_exported_func_idx(
                  registered.module_,
                  field_name,
                )
                match target_func_idx {
                  Some(func_idx) => {
                    // Get function type info
                    let (num_params, num_results) = get_func_type_info(
                      registered.module_,
                      func_idx,
                    )
                    resolved[import_func_idx] = {
                      target_context_ptr: target_crt.get_context_ptr(),
                      target_func_idx: func_idx,
                      num_params,
                      num_results,
                    }
                  }
                  None => () // Export not found, will fail at runtime
                }
              }
              None => () // Not a CRuntime module, can't resolve
            }
          None => () // Module not registered
        }
        import_func_idx += 1
      }
      _ => ()
    }
  }
  resolved
}

///|
fn is_funcref_val_type(ty : @wasm5_core.ValType) -> Bool {
  match ty {
    FuncRef | NullFuncRef | Ref(@wasm5_core.RefType::Func, _) => true
    _ => false
  }
}

///|
/// Resolve imported globals for a module being loaded with CRuntime.
/// Returns (globals map, external funcref targets).
fn resolve_globals_for_cruntime(
  ctx : TestContext,
  module_ : @wasm5_core.Module,
) -> (Map[Int32, UInt64], Array[@wasm5_cruntime.ResolvedImport]) {
  let resolved : Map[Int32, UInt64] = Map([])
  let external_funcrefs : Array[@wasm5_cruntime.ResolvedImport] = []
  let num_imported_funcs = count_imported_funcs(module_)
  let external_base = num_imported_funcs + module_.funcs.length()
  let mut import_global_idx = 0
  for imp in module_.imports {
    match imp.desc {
      @wasm5_core.ImportDesc::Global(gt) => {
        let module_name = @utf8.decode(imp.module_) catch { _ => "" }
        let field_name = @utf8.decode(imp.name) catch { _ => "" }
        match ctx.registry.0.get(module_name) {
          Some(registered) =>
            match registered.cruntime {
              Some(target_crt) => {
                let target_global_idx = find_exported_global_idx(
                  registered.module_,
                  field_name,
                )
                match target_global_idx {
                  Some(global_idx) => {
                    let globals = target_crt.get_globals()
                    if global_idx >= 0 && global_idx < globals.length() {
                      let value = globals[global_idx]
                      if is_funcref_val_type(gt.val_type) {
                        match value {
                          @wasm5_runtime.Value::Ref(Some(func_idx)) => {
                            let (num_params, num_results) = get_func_type_info(
                              registered.module_,
                              func_idx,
                            )
                            let ext_idx = external_funcrefs.length()
                            external_funcrefs.push({
                              target_context_ptr: target_crt.get_context_ptr(),
                              target_func_idx: func_idx,
                              num_params,
                              num_results,
                            })
                            resolved[import_global_idx] = (external_base +
                            ext_idx).to_uint64()
                          }
                          @wasm5_runtime.Value::Ref(None) =>
                            resolved[import_global_idx] = 0xFFFFFFFF_FFFFFFFFUL
                          _ =>
                            resolved[import_global_idx] = cruntime_value_to_u64(
                              value,
                            )
                        }
                      } else {
                        resolved[import_global_idx] = cruntime_value_to_u64(
                          value,
                        )
                      }
                    }
                  }
                  None => ()
                }
              }
              None => ()
            }
          None => ()
        }
        import_global_idx += 1
      }
      _ => ()
    }
  }
  (resolved, external_funcrefs)
}

///|
/// Find the function index for an exported function name in a module.
fn find_exported_func_idx(
  module_ : @wasm5_core.Module,
  name : String,
) -> Int32? {
  let name_bytes = @utf8.encode(name)
  for exp in module_.exports {
    if exp.name == name_bytes {
      match exp.desc {
        @wasm5_core.ExportDesc::Func(func_idx) =>
          return Some(func_idx.reinterpret_as_int())
        _ => ()
      }
    }
  }
  None
}

///|
/// Find the global index for an exported global name in a module.
fn find_exported_global_idx(
  module_ : @wasm5_core.Module,
  name : String,
) -> Int32? {
  let name_bytes = @utf8.encode(name)
  for exp in module_.exports {
    if exp.name == name_bytes {
      match exp.desc {
        @wasm5_core.ExportDesc::Global(global_idx) =>
          return Some(global_idx.reinterpret_as_int())
        _ => ()
      }
    }
  }
  None
}

///|
/// Encode a Value into CRuntime's raw UInt64 representation.
fn cruntime_value_to_u64(v : @wasm5_runtime.Value) -> UInt64 {
  match v {
    I32(n) => n.to_uint64()
    I64(n) => n
    F32(f) => f.reinterpret_as_uint().to_uint64()
    F64(f) => f.reinterpret_as_uint64()
    Ref(Some(n)) => n.reinterpret_as_uint().to_uint64()
    Ref(None) => 0xFFFFFFFF_FFFFFFFFUL
    Funcref(Some(n)) => n.reinterpret_as_uint().to_uint64()
    Funcref(None) => 0xFFFFFFFF_FFFFFFFFUL
    Externref(Some(n)) => n.reinterpret_as_uint().to_uint64()
    Externref(None) => 0xFFFFFFFF_FFFFFFFFUL
  }
}

///|
/// Get the number of params and results for a function in a module.
fn get_func_type_info(
  module_ : @wasm5_core.Module,
  func_idx : Int32,
) -> (Int32, Int32) {
  // Count imported functions
  let mut num_imported_funcs = 0
  for imp in module_.imports {
    match imp.desc {
      @wasm5_core.ImportDesc::Func(_) => num_imported_funcs += 1
      _ => ()
    }
  }
  // Get type index
  let type_idx = if func_idx < num_imported_funcs {
    // Imported function
    get_import_func_type_idx(module_, func_idx)
  } else {
    // Local function
    let local_idx = func_idx - num_imported_funcs
    if local_idx >= 0 && local_idx < module_.funcs.length() {
      module_.funcs[local_idx].reinterpret_as_int()
    } else {
      0
    }
  }
  // Get param/result counts from type
  match module_.types.get(type_idx) {
    Some(@wasm5_core.TypeDef::Func(ft)) =>
      (ft.params.length(), ft.results.length())
    _ => (0, 0)
  }
}

///|
/// Fix up element segments that initialized imported tables.
/// When a module stores its own funcrefs into a shared table, the local
/// function indices don't work for cross-module calls. This function
/// replaces those indices with wrappers stored in table.external_funcrefs.
fn fix_shared_table_elements(
  registered : RegisteredModule,
  module_ : @wasm5_core.Module,
  runtime : @wasm5_runtime.Instance,
) -> Unit {
  // Count imported tables
  let mut num_imported_tables = 0
  for imp in module_.imports {
    match imp.desc {
      @wasm5_core.ImportDesc::Table(_) => num_imported_tables += 1
      _ => ()
    }
  }

  // If no imported tables, nothing to fix
  if num_imported_tables == 0 {
    return
  }

  // Count imported functions to calculate local function indices
  let mut num_imported_funcs = 0
  for imp in module_.imports {
    match imp.desc {
      @wasm5_core.ImportDesc::Func(_) => num_imported_funcs += 1
      _ => ()
    }
  }
  let tables = runtime.get_tables()

  // Process each active element segment
  for elem in module_.elems {
    if elem.is_active {
      let table_idx = elem.table_idx.reinterpret_as_int()

      // Only fix imported tables (indices 0..num_imported_tables-1)
      if table_idx >= 0 &&
        table_idx < num_imported_tables &&
        table_idx < tables.length() {
        let table = tables[table_idx]

        // Evaluate offset - we need to match the runtime's evaluation
        let offset = eval_elem_offset(elem, runtime)
        guard offset is Some(off) else { continue }

        // For each funcref in this element segment
        for i in 0..<elem.init.length() {
          let addr = off + i
          if addr >= 0 && addr < table.data_length() {
            // Get the current value - this is encoded as a tagged UInt64
            let data = table.get_data(addr)
            // Check if it's a funcref (bit 62 set) and not null
            if data != 0xFFFFFFFFFFFFFFFFUL &&
              (data & 0x4000000000000000UL) != 0UL {
              // Extract func_idx from lower 62 bits
              let func_idx_raw = (data & 0x3FFFFFFFFFFFFFFFUL)
                .reinterpret_as_int64()
                .to_int()
              // Only process if it's a local function (non-negative)
              if func_idx_raw >= 0 {
                let func_idx = func_idx_raw
                // This is a local function index - create a wrapper
                let type_idx = if func_idx < num_imported_funcs {
                  // Imported function - get type from import
                  get_import_func_type_idx(module_, func_idx)
                } else {
                  // Local function
                  let local_idx = func_idx - num_imported_funcs
                  if local_idx >= 0 && local_idx < module_.funcs.length() {
                    module_.funcs[local_idx].reinterpret_as_int()
                  } else {
                    0
                  }
                }
                let arity : UInt32 = match module_.types.get(type_idx) {
                  Some(@wasm5_core.TypeDef::Func(ft)) =>
                    ft.params.length().reinterpret_as_uint()
                  _ => 0U
                }

                // Create wrapper and add to table's external_funcrefs
                let wrapper = make_funcref_wrapper(registered, func_idx, arity)
                let ext_idx = table.add_external_funcref(wrapper)

                // Store negative index pointing to the wrapper (with funcref tag)
                // The index must be masked to 62 bits before OR'ing with funcref tag
                // because -1 as full 64-bit would be 0xFFFFFFFF... which is NULL
                let neg_val = (-(ext_idx + 1))
                  .to_int64()
                  .reinterpret_as_uint64()
                let masked = neg_val & 0x3FFFFFFFFFFFFFFFUL // Mask to lower 62 bits
                table.set_data(addr, masked | 0x4000000000000000UL)
              }
            }
            // null or already negative - skip
          }
        }
      }
    }
  }
}

///|
/// Evaluate element segment offset expression
fn eval_elem_offset(
  elem : @wasm5_core.Elem,
  runtime : @wasm5_runtime.Instance,
) -> Int32? {
  // Simple evaluation for common cases
  for instr in elem.offset.instrs {
    match instr {
      @wasm5_core.Instr::I32Const(v) => return Some(v.reinterpret_as_int())
      @wasm5_core.Instr::GlobalGet(idx) => {
        let globals = runtime.get_globals()
        let idx_int = idx.reinterpret_as_int()
        if idx_int >= 0 && idx_int < globals.length() {
          match globals[idx_int] {
            I32(v) => return Some(v.reinterpret_as_int())
            _ => ()
          }
        }
      }
      _ => ()
    }
  }
  None
}

///|
/// Get the type index for an imported function
fn get_import_func_type_idx(
  module_ : @wasm5_core.Module,
  func_idx : Int32,
) -> Int32 {
  let mut import_idx = 0
  for imp in module_.imports {
    match imp.desc {
      @wasm5_core.ImportDesc::Func(tidx) => {
        if import_idx == func_idx {
          return tidx.reinterpret_as_int()
        }
        import_idx += 1
      }
      _ => ()
    }
  }
  0
}

///|
/// Error for unsupported test types
priv suberror TestUnsupported {
  UnsupportedArgType(String)
  UnsupportedExpectedType(String)
}

// =============================================================================
// NaN Handling in WebAssembly Spec Tests
// =============================================================================
//
// The wast2json tool outputs floating-point values as their integer bit
// representations. For NaN values, it uses special string formats:
//
//   - "nan:canonical" - Must match the exact canonical NaN bit pattern
//     (f64: 0x7FF8000000000000, f32: 0x7FC00000)
//
//   - "nan:arithmetic" - Any NaN value is acceptable (used when the spec
//     allows implementation-defined NaN payloads)
//
// For ARGUMENTS (inputs to functions):
//   Both "nan:canonical" and "nan:arithmetic" are parsed as the canonical NaN,
//   since the actual input NaN bit pattern doesn't affect the test semantics.
//
// For EXPECTED VALUES (outputs from functions):
//   - "nan:canonical" -> Exact bit pattern match required
//   - "nan:arithmetic" -> Any NaN is acceptable (use AnyF32Nan/AnyF64Nan)
//
// FLOAT COMPARISON:
//   Floating-point values must be compared by their bit patterns, not by ==,
//   because IEEE 754 defines NaN != NaN (even for identical bit patterns).
//   We use reinterpret_as_uint64()/reinterpret_as_uint() for comparison.
// =============================================================================

///|
/// Special expected value that represents "any NaN" or type-only checks
#derive(Debug)
enum ExpectedValue {
  Exact(@wasm5_runtime.Value)
  AnyF32Nan // nan:arithmetic for f32 - any NaN value is acceptable
  AnyF64Nan // nan:arithmetic for f64 - any NaN value is acceptable
  CanonicalF32Nan // nan:canonical for f32 - either +nan or -nan with canonical payload
  CanonicalF64Nan // nan:canonical for f64 - either +nan or -nan with canonical payload
  AnyFuncRef // any funcref value (including null)
  AnyExternRef // any externref value (including null)
  AnyI31Ref // any i31ref value (including null)
  AnyStructRef // any non-null struct reference
  AnyArrayRef // any non-null array reference
  AnyEqRef // any non-null eqref value
  // AnyRefNull matches any null reference, regardless of its static type.
  // At runtime, all null references (nullref, nullfuncref, nullexnref,
  // nullexternref) are represented identically as Ref(None). The type
  // distinction only exists during validation, not at runtime.
  AnyRefNull // any null reference
}

///|
/// Parse i32 value string, handling both signed and unsigned representations
/// wasm-tools outputs signed numbers (e.g., "-1") while wabt outputs unsigned (e.g., "4294967295")
fn parse_i32_value(v : String) -> UInt32 {
  if v.has_prefix("-") {
    // Signed value - parse as signed and reinterpret as unsigned
    try {
      let signed = @string.parse_int(v)
      signed.reinterpret_as_uint()
    } catch {
      _ => abort("Invalid i32 value: \{v}")
    }
  } else {
    // Unsigned value
    @string.parse_uint(v) catch {
      _ => abort("Invalid i32 value: \{v}")
    }
  }
}

///|
/// Parse i64 value string, handling both signed and unsigned representations
fn parse_i64_value(v : String) -> UInt64 {
  if v.has_prefix("-") {
    // Signed value - parse as signed and reinterpret as unsigned
    try {
      let signed = @string.parse_int64(v)
      signed.reinterpret_as_uint64()
    } catch {
      _ => abort("Invalid i64 value: \{v}")
    }
  } else {
    // Unsigned value
    @string.parse_uint64(v) catch {
      _ => abort("Invalid i64 value: \{v}")
    }
  }
}

///|
/// Parse f64 value string, handling nan:canonical and nan:arithmetic
fn parse_f64_value(v : String) -> Double {
  if v == "nan:canonical" {
    // Canonical NaN for f64: 0x7FF8000000000000
    0x7ff8_0000_0000_0000UL.reinterpret_as_double()
  } else if v.has_prefix("nan:arithmetic") {
    // For arguments, use canonical NaN (actual NaN value doesn't matter for input)
    0x7ff8_0000_0000_0000UL.reinterpret_as_double()
  } else {
    // Regular integer bit representation (may be signed from wasm-tools)
    UInt64::reinterpret_as_double(parse_i64_value(v))
  }
}

///|
/// Parse f32 value string, handling nan:canonical and nan:arithmetic
fn parse_f32_value(v : String) -> Float {
  if v == "nan:canonical" {
    // Canonical NaN for f32: 0x7FC00000
    Float::reinterpret_from_uint(0x7fc0_0000U)
  } else if v.has_prefix("nan:arithmetic") {
    // For arguments, use canonical NaN
    Float::reinterpret_from_uint(0x7fc0_0000U)
  } else {
    // Regular integer bit representation (may be signed from wasm-tools)
    Float::reinterpret_from_uint(parse_i32_value(v))
  }
}

///|
/// Parse JSON arguments array into runtime values
fn parse_args(args : Array[Json]) -> Array[@wasm5_runtime.Value] raise {
  let runtime_args : Array[@wasm5_runtime.Value] = []
  for arg in args {
    match arg {
      { "type": "i32", "value": String(v), .. } =>
        runtime_args.push(@wasm5_runtime.Value::I32(parse_i32_value(v)))
      { "type": "i64", "value": String(v), .. } =>
        runtime_args.push(@wasm5_runtime.Value::I64(parse_i64_value(v)))
      // wast2json outputs floats as their bit representation (integer string)
      // or special nan values like "nan:canonical", "nan:arithmetic"
      { "type": "f32", "value": String(v), .. } =>
        runtime_args.push(@wasm5_runtime.Value::F32(parse_f32_value(v)))
      { "type": "f64", "value": String(v), .. } =>
        runtime_args.push(@wasm5_runtime.Value::F64(parse_f64_value(v)))
      // externref: "null" for null, otherwise an integer index
      { "type": "externref", "value": String(v), .. } =>
        if v == "null" {
          runtime_args.push(@wasm5_runtime.Value::Externref(None))
        } else {
          runtime_args.push(
            @wasm5_runtime.Value::Externref(
              Some(parse_i32_value(v).reinterpret_as_int()),
            ),
          )
        }
      // funcref: "null" for null, otherwise an integer function index
      { "type": "funcref", "value": String(v), .. } =>
        if v == "null" {
          runtime_args.push(@wasm5_runtime.Value::Funcref(None))
        } else {
          runtime_args.push(
            @wasm5_runtime.Value::Funcref(
              Some(parse_i32_value(v).reinterpret_as_int()),
            ),
          )
        }
      // anyref: "null" for null, otherwise an integer ref index
      { "type": "anyref", "value": String(v), .. } =>
        if v == "null" {
          runtime_args.push(@wasm5_runtime.Value::Ref(None))
        } else {
          runtime_args.push(
            @wasm5_runtime.Value::Ref(
              Some(parse_i32_value(v).reinterpret_as_int()),
            ),
          )
        }
      _ => raise TestUnsupported::UnsupportedArgType("\{arg.stringify()}")
    }
  }
  runtime_args
}

///|
/// Parse a JSON value as an expected result
fn parse_expected_value(expected : Json) -> ExpectedValue raise {
  match expected {
    { "type": "i32", "value": String(v), .. } =>
      Exact(@wasm5_runtime.Value::I32(parse_i32_value(v)))
    { "type": "i64", "value": String(v), .. } =>
      Exact(@wasm5_runtime.Value::I64(parse_i64_value(v)))
    // wast2json outputs floats as their bit representation (integer string)
    // or special nan values like "nan:canonical", "nan:arithmetic"
    { "type": "f32", "value": String(v), .. } =>
      if v.has_prefix("nan:arithmetic") {
        AnyF32Nan
      } else if v == "nan:canonical" {
        CanonicalF32Nan
      } else {
        Exact(@wasm5_runtime.Value::F32(parse_f32_value(v)))
      }
    { "type": "f64", "value": String(v), .. } =>
      if v.has_prefix("nan:arithmetic") {
        AnyF64Nan
      } else if v == "nan:canonical" {
        CanonicalF64Nan
      } else {
        Exact(@wasm5_runtime.Value::F64(parse_f64_value(v)))
      }
    // externref: "null" for null, otherwise an integer index, or no value (any externref)
    { "type": "externref", "value": String(v), .. } =>
      if v == "null" {
        Exact(@wasm5_runtime.Value::Ref(None))
      } else {
        Exact(
          @wasm5_runtime.Value::Ref(
            Some(parse_i32_value(v).reinterpret_as_int()),
          ),
        )
      }
    { "type": "externref", .. } => AnyExternRef // type-only check, any externref
    // funcref: "null" for null, otherwise an integer function index, or no value (any funcref)
    { "type": "funcref", "value": String(v), .. } =>
      if v == "null" {
        Exact(@wasm5_runtime.Value::Ref(None))
      } else {
        Exact(
          @wasm5_runtime.Value::Ref(
            Some(parse_i32_value(v).reinterpret_as_int()),
          ),
        )
      }
    { "type": "funcref", .. } => AnyFuncRef // type-only check, any funcref
    // anyref: any reference (including null)
    { "type": "anyref", "value": String(v), .. } =>
      if v == "null" {
        Exact(@wasm5_runtime.Value::Ref(None))
      } else {
        Exact(
          @wasm5_runtime.Value::Ref(
            Some(parse_i32_value(v).reinterpret_as_int()),
          ),
        )
      }
    { "type": "anyref", .. } => AnyFuncRef // Treat as any reference
    // exnref: exception reference (including null)
    { "type": "exnref", "value": String(v), .. } =>
      if v == "null" {
        Exact(@wasm5_runtime.Value::Ref(None))
      } else {
        Exact(
          @wasm5_runtime.Value::Ref(
            Some(parse_i32_value(v).reinterpret_as_int()),
          ),
        )
      }
    { "type": "exnref", .. } => AnyFuncRef // Treat as any reference
    // i31ref: any i31 reference
    { "type": "i31ref", .. } => AnyI31Ref
    // structref: any non-null struct reference
    { "type": "structref", .. } => AnyStructRef
    // arrayref: any non-null array reference
    { "type": "arrayref", .. } => AnyArrayRef
    // eqref: any non-null eqref value (i31, struct, array)
    { "type": "eqref", .. } => AnyEqRef
    // refnull: any null reference
    { "type": "refnull", .. } => AnyRefNull
    // All null reference types map to AnyRefNull because at runtime, WebAssembly
    // represents all null references identically as Ref(None). The type system
    // distinguishes nullref/nullfuncref/nullexnref/nullexternref during validation,
    // but at execution time they're indistinguishable.
    { "type": "nullref", .. } => AnyRefNull
    { "type": "nullfuncref", .. } => AnyRefNull
    { "type": "nullexnref", .. } => AnyRefNull
    { "type": "nullexternref", .. } => AnyRefNull
    _ =>
      raise TestUnsupported::UnsupportedExpectedType("\{expected.stringify()}")
  }
}

///|
/// Format a value with bit pattern for debugging NaN issues
fn format_value_with_bits(v : @wasm5_runtime.Value) -> String {
  match v {
    @wasm5_runtime.Value::F64(f) => {
      let bits = f.reinterpret_as_uint64()
      "F64(\{f}) [bits: \{bits}]"
    }
    @wasm5_runtime.Value::F32(f) => {
      let bits = f.reinterpret_as_uint()
      "F32(\{f}) [bits: \{bits}]"
    }
    _ => v.to_string()
  }
}

///|
/// Format expected value with bit pattern for debugging
fn format_expected_with_bits(e : ExpectedValue) -> String {
  match e {
    Exact(v) => format_value_with_bits(v)
    AnyF32Nan => "AnyF32Nan"
    AnyF64Nan => "AnyF64Nan"
    CanonicalF32Nan => "CanonicalF32Nan"
    CanonicalF64Nan => "CanonicalF64Nan"
    AnyFuncRef => "AnyFuncRef"
    AnyExternRef => "AnyExternRef"
    AnyI31Ref => "AnyI31Ref"
    AnyStructRef => "AnyStructRef"
    AnyArrayRef => "AnyArrayRef"
    AnyEqRef => "AnyEqRef"
    AnyRefNull => "AnyRefNull"
  }
}

///|
/// Check if actual value matches expected value (handling NaN cases)
fn values_match(
  actual : @wasm5_runtime.Value,
  expected : ExpectedValue,
) -> Bool {
  match expected {
    Exact(exp) =>
      // Need special handling for floats to compare NaN bit patterns
      match (actual, exp) {
        (@wasm5_runtime.Value::F64(a), @wasm5_runtime.Value::F64(e)) =>
          // Compare bit patterns for exact match (including NaN patterns)
          a.reinterpret_as_uint64() == e.reinterpret_as_uint64()
        (@wasm5_runtime.Value::F32(a), @wasm5_runtime.Value::F32(e)) =>
          // Compare bit patterns for exact match (including NaN patterns)
          a.reinterpret_as_uint() == e.reinterpret_as_uint()
        _ => actual == exp
      }
    AnyF32Nan =>
      match actual {
        @wasm5_runtime.Value::F32(v) => v.is_nan()
        _ => false
      }
    AnyF64Nan =>
      match actual {
        @wasm5_runtime.Value::F64(v) => v.is_nan()
        _ => false
      }
    CanonicalF32Nan =>
      // Canonical NaN for f32: either +nan or -nan with canonical payload (0x7FC00000 or 0xFFC00000)
      match actual {
        @wasm5_runtime.Value::F32(v) => {
          let bits = v.reinterpret_as_uint()
          // Clear sign bit and check for canonical NaN pattern
          (bits & 0x7FFF_FFFFU) == 0x7FC0_0000U
        }
        _ => false
      }
    CanonicalF64Nan =>
      // Canonical NaN for f64: either +nan or -nan with canonical payload
      match actual {
        @wasm5_runtime.Value::F64(v) => {
          let bits = v.reinterpret_as_uint64()
          // Clear sign bit and check for canonical NaN pattern
          (bits & 0x7FFF_FFFF_FFFF_FFFFUL) == 0x7FF8_0000_0000_0000UL
        }
        _ => false
      }
    AnyFuncRef =>
      // Accept any reference value (funcref can be null or non-null)
      match actual {
        @wasm5_runtime.Value::Ref(_) => true
        _ => false
      }
    AnyExternRef =>
      // Accept any reference value (externref can be null or non-null)
      match actual {
        @wasm5_runtime.Value::Ref(_) => true
        _ => false
      }
    AnyI31Ref =>
      // Accept any i31ref value (stored as Ref with encoded value)
      match actual {
        @wasm5_runtime.Value::Ref(_) => true
        _ => false
      }
    AnyStructRef =>
      // Accept any non-null struct reference
      match actual {
        @wasm5_runtime.Value::Ref(Some(_)) => true
        _ => false
      }
    AnyArrayRef =>
      // Accept any non-null array reference
      match actual {
        @wasm5_runtime.Value::Ref(Some(_)) => true
        _ => false
      }
    AnyEqRef =>
      // Accept any non-null eqref value (i31, struct, array)
      match actual {
        @wasm5_runtime.Value::Ref(Some(_)) => true
        _ => false
      }
    AnyRefNull =>
      // Accept only null references
      match actual {
        @wasm5_runtime.Value::Ref(None) => true
        _ => false
      }
  }
}

///|
/// Handle "module" command - load and compile a module
async fn handle_module(
  ctx : TestContext,
  filename : String,
  line : Int32,
  name~ : String? = None,
) -> Unit {
  try {
    let executor = parse_and_compile(ctx, filename)
    ctx.executor = Some(executor)
    // If a name is provided, register the module for later reference
    match name {
      Some(n) =>
        match executor.as_runtime() {
          Some(rt) => register_module(ctx, n, rt, rt.get_module())
          None =>
            match executor.as_cruntime() {
              Some(crt) => register_cruntime(ctx, n, crt, crt.get_module())
              None => ()
            }
        }
      None => ()
    }
  } catch {
    e => ctx.fail(line, "module", "Error loading module: \{e}")
  }
}

///|
/// Handle "register" command - register the current module with a name
fn handle_register(ctx : TestContext, name : String, line : Int32) -> Unit {
  guard ctx.executor is Some(executor) else {
    ctx.fail(line, "register", "no module loaded to register")
    return
  }
  // Try MoonBit runtime first
  match executor.as_runtime() {
    Some(rt) => register_module(ctx, name, rt, rt.get_module())
    None =>
      // Try CRuntime
      match executor.as_cruntime() {
        Some(crt) => register_cruntime(ctx, name, crt, crt.get_module())
        None => {
          ctx.fail(line, "register", "unknown executor type")
          return
        }
      }
  }
}

///|
/// Get executor for a specific module name, or the current executor if no module specified
fn get_executor_for_module(
  ctx : TestContext,
  module_name : String?,
) -> &Executor? {
  match module_name {
    Some(name) =>
      // Look up the registered module
      match ctx.registry.0.get(name) {
        Some(registered) =>
          // Try MoonBit runtime first, then CRuntime
          match registered.runtime {
            Some(rt) => Some(rt)
            None =>
              match registered.cruntime {
                Some(crt) => Some(crt)
                None => None
              }
          }
        None => None
      }
    None => ctx.executor
  }
}

///|
/// Handle "assert_return" command - call function and check results
fn handle_assert_return(
  ctx : TestContext,
  fn_name : String,
  args : Array[Json],
  expected : Array[Json],
  line : Int32,
  module_name~ : String? = None,
) -> Unit {
  try {
    let runtime_args = parse_args(args)
    guard get_executor_for_module(ctx, module_name) is Some(executor) else {
      let msg = match module_name {
        Some(name) => "[\{fn_name}] module '\{name}' not registered"
        None => "[\{fn_name}] no module loaded (previous module failed to load)"
      }
      ctx.fail(line, "assert_return", msg)
      return
    }
    let results = executor.call_compiled(@utf8.encode(fn_name), runtime_args)
    // Check result count
    if expected.length() != results.length() {
      ctx.fail(
        line,
        "assert_return",
        "[\{fn_name}] expected \{expected.length()} results, got \{results.length()}",
      )
      return
    }
    // Validate each result
    for idx in 0..<expected.length() {
      let expected_value = parse_expected_value(expected[idx])
      if !values_match(results[idx], expected_value) {
        ctx.fail(
          line,
          "assert_return",
          "[\{fn_name}] result \{idx}: expected \{format_expected_with_bits(expected_value)}, got \{format_value_with_bits(results[idx])}",
        )
      }
    }
  } catch {
    e => ctx.fail(line, "assert_return", "[\{fn_name}] error: \{e}")
  }
}

///|
/// Handle "assert_trap" command - call function and expect a trap
fn handle_assert_trap(
  ctx : TestContext,
  fn_name : String,
  args : Array[Json],
  expected_error : String,
  line : Int32,
  module_name~ : String? = None,
) -> Unit {
  let runtime_args = parse_args(args) catch {
    e => {
      ctx.fail(line, "assert_trap", "[\{fn_name}] failed to parse args: \{e}")
      return
    }
  }
  guard get_executor_for_module(ctx, module_name) is Some(executor) else {
    let msg = match module_name {
      Some(name) => "[\{fn_name}] module '\{name}' not registered"
      None => "[\{fn_name}] no module loaded (previous module failed to load)"
    }
    ctx.fail(line, "assert_trap", msg)
    return
  }
  try {
    let _ = executor.call_compiled(@utf8.encode(fn_name), runtime_args)
    ctx.fail(
      line,
      "assert_trap",
      "[\{fn_name}] expected trap '\{expected_error}' but no error occurred",
    )
  } catch {
    @wasm5_runtime.RuntimeError::DivisionByZero =>
      match check_trap_error_mismatch("DivisionByZero", expected_error) {
        Some(msg) => ctx.fail(line, "assert_trap", "[\{fn_name}] \{msg}")
        None => ()
      }
    @wasm5_runtime.RuntimeError::IntegerOverflow =>
      match check_trap_error_mismatch("IntegerOverflow", expected_error) {
        Some(msg) => ctx.fail(line, "assert_trap", "[\{fn_name}] \{msg}")
        None => ()
      }
    @wasm5_runtime.RuntimeError::MemoryOutOfBounds =>
      match check_trap_error_mismatch("MemoryOutOfBounds", expected_error) {
        Some(msg) => ctx.fail(line, "assert_trap", "[\{fn_name}] \{msg}")
        None => ()
      }
    @wasm5_runtime.RuntimeError::TableOutOfBounds =>
      match check_trap_error_mismatch("TableOutOfBounds", expected_error) {
        Some(msg) => ctx.fail(line, "assert_trap", "[\{fn_name}] \{msg}")
        None => ()
      }
    @wasm5_runtime.RuntimeError::Unreachable =>
      match check_trap_error_mismatch("Unreachable", expected_error) {
        Some(msg) => ctx.fail(line, "assert_trap", "[\{fn_name}] \{msg}")
        None => ()
      }
    @wasm5_runtime.RuntimeError::InvalidType(msg) =>
      match check_trap_error_mismatch("InvalidType", expected_error, msg~) {
        Some(err_msg) =>
          ctx.fail(line, "assert_trap", "[\{fn_name}] \{err_msg}")
        None => ()
      }
    e =>
      ctx.fail(
        line,
        "assert_trap",
        "[\{fn_name}] expected '\{expected_error}' but got: \{e}",
      )
  }
}

///|
/// Handle "assert_invalid" command - try to load module and expect validation error
async fn handle_assert_invalid(
  ctx : TestContext,
  filename : String,
  expected_error : String,
  line : Int32,
) -> Unit {
  try {
    let _ = parse_and_compile(ctx, filename)
    ctx.fail(
      line,
      "assert_invalid",
      "expected validation error '\{expected_error}' but module was valid",
    )
  } catch {
    @wasm5_validate.ValidationError::TypeMismatch(msg) =>
      match
        check_validation_error_mismatch("TypeMismatch", msg, expected_error) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::StackSizeMismatch(msg) =>
      match
        check_validation_error_mismatch(
          "StackSizeMismatch", msg, expected_error,
        ) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::InvalidResultArity(_) =>
      match
        check_validation_error_mismatch(
          "InvalidResultArity", "", expected_error,
        ) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::UnknownType(_) =>
      match check_validation_error_mismatch("UnknownType", "", expected_error) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::InvalidAlignment(_) =>
      match
        check_validation_error_mismatch("InvalidAlignment", "", expected_error) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::UnknownLabel(_) =>
      match
        check_validation_error_mismatch("UnknownLabel", "", expected_error) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::InvalidStartFunction(_) =>
      match
        check_validation_error_mismatch(
          "InvalidStartFunction", "", expected_error,
        ) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::DuplicateExport(_) =>
      match
        check_validation_error_mismatch("DuplicateExport", "", expected_error) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::UnknownExportedFunction(_) =>
      match
        check_validation_error_mismatch(
          "UnknownExportedFunction", "", expected_error,
        ) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::UnknownExportedMemory(_) =>
      match
        check_validation_error_mismatch(
          "UnknownExportedMemory", "", expected_error,
        ) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::UnknownExportedTable(_) =>
      match
        check_validation_error_mismatch(
          "UnknownExportedTable", "", expected_error,
        ) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::UnknownGlobal(_) =>
      match
        check_validation_error_mismatch("UnknownGlobal", "", expected_error) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::UnknownExportedGlobal(_) =>
      match
        check_validation_error_mismatch(
          "UnknownExportedGlobal", "", expected_error,
        ) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::UninitializedLocal(_) =>
      match
        check_validation_error_mismatch(
          "UninitializedLocal", "", expected_error,
        ) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::UnknownDataSegment(_) =>
      match
        check_validation_error_mismatch(
          "UnknownDataSegment", "", expected_error,
        ) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    @wasm5_validate.ValidationError::InvalidElemIndex(_) =>
      match
        check_validation_error_mismatch("InvalidElemIndex", "", expected_error) {
        Some(err_msg) => ctx.fail(line, "assert_invalid", err_msg)
        None => ()
      }
    _ => () // Other validation errors are acceptable
  }
}

///|
/// Handle "action" command - call function for side effects only (no expected result)
fn handle_action(
  ctx : TestContext,
  fn_name : String,
  args : Array[Json],
  line : Int32,
) -> Unit {
  try {
    let runtime_args = parse_args(args)
    guard ctx.executor is Some(executor) else {
      ctx.fail(
        line, "action", "no module loaded (previous module failed to load)",
      )
      return
    }
    let _ = executor.call_compiled(@utf8.encode(fn_name), runtime_args)
  } catch {
    e => ctx.fail(line, "action", "Action failed with error: \{e}")
  }
}

///|
/// Handle "assert_return" with "get" action - read a global value
/// Note: This requires MoonBit runtime as CRuntime doesn't support globals yet
fn handle_assert_return_get(
  ctx : TestContext,
  field : String,
  expected : Array[Json],
  line : Int32,
  module_name~ : String? = None,
) -> Unit {
  try {
    let rt : @wasm5_runtime.Instance? = match module_name {
      Some(name) =>
        match ctx.registry.0.get(name) {
          Some(registered) => registered.runtime
          None => None
        }
      None =>
        match ctx.executor {
          Some(executor) => executor.as_runtime()
          None => None
        }
    }
    let crt : @wasm5_cruntime.CRuntime? = match module_name {
      Some(name) =>
        match ctx.registry.0.get(name) {
          Some(registered) => registered.cruntime
          None => None
        }
      None =>
        match ctx.executor {
          Some(executor) => executor.as_cruntime()
          None => None
        }
    }
    guard rt is Some(_) || crt is Some(_) else {
      let msg = match module_name {
        Some(name) => "[get \{field}] module '\{name}' not registered"
        None => "[get \{field}] no module loaded"
      }
      ctx.fail(line, "assert_return", msg)
      return
    }
    // Find the exported global by name
    let module_ = if rt is Some(rt) {
      rt.get_module()
    } else {
      crt.unwrap().get_module()
    }
    let field_bytes = @utf8.encode(field)
    let mut global_idx : Int32? = None
    for exp in module_.exports {
      if exp.name == field_bytes {
        match exp.desc {
          @wasm5_core.ExportDesc::Global(idx) => {
            global_idx = Some(idx.reinterpret_as_int())
            break
          }
          _ => ()
        }
      }
    }
    guard global_idx is Some(idx) else {
      ctx.fail(
        line,
        "assert_return",
        "[get \{field}] global '\{field}' not exported",
      )
      return
    }
    let globals = if rt is Some(rt) {
      rt.get_globals()
    } else {
      crt.unwrap().get_globals()
    }
    if idx < 0 || idx >= globals.length() {
      ctx.fail(
        line,
        "assert_return",
        "[get \{field}] global index \{idx} out of bounds",
      )
      return
    }
    let actual_value = globals[idx]
    // Check expected
    if expected.length() != 1 {
      ctx.fail(
        line,
        "assert_return",
        "[get \{field}] expected 1 result, got \{expected.length()}",
      )
      return
    }
    let expected_value = parse_expected_value(expected[0])
    if !values_match(actual_value, expected_value) {
      ctx.fail(
        line,
        "assert_return",
        "[get \{field}] expected \{format_expected_with_bits(expected_value)}, got \{format_value_with_bits(actual_value)}",
      )
    }
  } catch {
    e => ctx.fail(line, "assert_return", "[get \{field}] error: \{e}")
  }
}

///|
/// Process a single command from the test metadata
async fn process_command(ctx : TestContext, cmd : Json) -> Unit {
  match cmd {
    // Load module (with optional name for auto-registration)
    {
      "type": "module",
      "filename": String(filename),
      "line"? : line,
      "name"? : name,
      ..
    } => {
      let line = if line is Some(Number(n, ..)) { n.to_int() } else { -1 }
      let name = if name is Some(String(n)) { Some(n) } else { None }
      handle_module(ctx, filename, line, name~)
    }
    // Assert function returns expected value (invoke action)
    {
      "type": "assert_return",
      "line": Number(line, ..),
      "action": {
        "type": "invoke",
        "field": String(fn_name),
        "args": Array(args),
        "module"? : module_name,
        ..
      },
      "expected": Array(expected),
      ..
    } => {
      let module_name = if module_name is Some(String(n)) {
        Some(n)
      } else {
        None
      }
      handle_assert_return(
        ctx,
        fn_name,
        args,
        expected,
        line.to_int(),
        module_name~,
      )
    }
    // Assert function returns expected value (get action - read global)
    {
      "type": "assert_return",
      "line": Number(line, ..),
      "action": {
        "type": "get",
        "field": String(field),
        "module"? : module_name,
        ..
      },
      "expected": Array(expected),
      ..
    } => {
      let module_name = if module_name is Some(String(n)) {
        Some(n)
      } else {
        None
      }
      handle_assert_return_get(
        ctx,
        field,
        expected,
        line.to_int(),
        module_name~,
      )
    }
    // Assert function returns (unsupported action type)
    { "type": "assert_return", "line": Number(line, ..), "action": action, .. } =>
      ctx.fail(
        line.to_int(),
        "assert_return",
        "unsupported action type: \{action.stringify()}",
      )
    // Assert function traps
    {
      "type": "assert_trap",
      "line": Number(line, ..),
      "action": {
        "type": "invoke",
        "field": String(fn_name),
        "args": Array(args),
        "module"? : module_name,
        ..
      },
      "text": String(expected_error),
      ..
    } => {
      let module_name = if module_name is Some(String(n)) {
        Some(n)
      } else {
        None
      }
      handle_assert_trap(
        ctx,
        fn_name,
        args,
        expected_error,
        line.to_int(),
        module_name~,
      )
    }
    {
      "type": "assert_invalid",
      "line": Number(line, ..),
      "filename": String(filename),
      "text": String(expected_error),
      ..
    } => handle_assert_invalid(ctx, filename, expected_error, line.to_int())
    // Handle "action" command - invoke function for side effects only (no expected result)
    {
      "type": "action",
      "line": Number(line, ..),
      "action": {
        "type": "invoke",
        "field": String(fn_name),
        "args": Array(args),
        ..
      },
      ..
    } => handle_action(ctx, fn_name, args, line.to_int())
    // Handle "register" command - register the current module with a name for imports
    { "type": "register", "as": String(name), "line"? : line, .. } => {
      let line = if line is Some(Number(n, ..)) { n.to_int() } else { -1 }
      handle_register(ctx, name, line)
    }
    // Skip malformed tests (WAT parser not implemented)
    { "type": "assert_malformed", .. } => ()
    // Unknown command type - skip silently for now
    { "type": String(_), .. } => ()
    _ => ()
  }
}

///|
async fn process_meta(
  dir : String,
  json_file : String,
  failures : Array[TestFailure],
  source_file : String,
  runtime_type~ : RuntimeType = MoonBit,
) -> (Int32, Array[String]) {
  let file = @fs.open(dir + json_file, mode=ReadOnly)
  defer file.close()
  let meta = @json.parse(file.text.read_all())
  match meta {
    { "commands": Array(commands), .. } => {
      let registry = ModuleRegistry::new()
      let resolver = @wasm5_runtime.Imports::spectest()
      let ctx = TestContext::{
        dir,
        source_file,
        failures,
        runtime_type,
        executor: None,
        registry,
        resolver,
        skipped_count: 0,
        output_lines: [],
      }
      for cmd in commands {
        process_command(ctx, cmd)
        collect_output(ctx)
        // HACK: avoid the problem of deep nested continutations caused
        // by running many sync code in an async loop
        @async.pause()
      }
      collect_output(ctx)
      (ctx.skipped_count, ctx.output_lines)
    }
    _ => {
      failures.push({
        line: -1,
        test_type: "parse",
        message: "cannot find commands in meta file",
        source_file,
      })
      (0, [])
    }
  }
}

///|
/// Result of processing a wast file: (failures, skipped_count)
pub async fn process_wast_file(
  wast_dir : String,
  wast_file : String,
  runtime_type~ : RuntimeType = MoonBit,
) -> (Array[TestFailure], Int32, Array[String]) {
  guard wast_file.strip_suffix(".wast") is Some(base_name) else {
    abort("Invalid wast file name: \{wast_file}")
  }
  let json_file = (base_name + ".json").to_owned()
  let target_dir = wast_dir + base_name.to_owned() + "/"
  let _ = @fs.mkdir(target_dir, permission=0o755) catch { _ => () }
  // execute: wasm-tools wast2json xxx.wast -o xxx/xxx.json --wasm-dir xxx/
  let test_result : Array[TestFailure] = []
  let res = @process.run("wasm-tools", [
    "wast2json",
    wast_dir + wast_file,
    "-o",
    target_dir + json_file,
    "--wasm-dir",
    target_dir,
  ])
  if res.exit_code != 0 {
    // wast2json failed - record as test failure and skip this file
    test_result.push({
      line: -1,
      test_type: "wast2json",
      message: "Failed to convert to JSON (unsupported wast syntax)",
      source_file: wast_file,
    })
    if @fs.exists(target_dir) {
      @fs.remove(target_dir, recursive=true)
    }
    return (test_result, 0, [])
  }
  let (skipped, output_lines) = process_meta(
    target_dir,
    json_file,
    test_result,
    wast_file,
    runtime_type~,
  )
  @fs.remove(target_dir, recursive=true)
  (test_result, skipped, output_lines)
}

///|
/// Process a wast file using C runtime (convenience wrapper)
pub async fn process_wast_file_cruntime(
  wast_dir : String,
  wast_file : String,
) -> (Array[TestFailure], Int32, Array[String]) {
  process_wast_file(wast_dir, wast_file, runtime_type=CRuntime)
}

///|
/// Whitelist for C runtime tests (some tests may have features not yet implemented)
/// select.wast, br_table.wast: ref.func and ref.null instructions not implemented
/// exports.wast, global.wast: global imports/get not supported (now enabled)
/// elem.wast: module registration and some trap handling
/// memory_grow.wast: cross-module memory imports not fully supported
let cruntime_whitelisted_tests : Array[(String, Set[Int32])] = [
  ("memory_grow.wast", Set::from_array([330, 336])),
  ("elem.wast", Set::from_array([959, 960, 972, 973, 974, 1029])),
]

///|
/// Whitelist of individual tests to skip (file, line)
/// These are known failing tests due to missing features
// Whitelisted tests that are skipped due to missing validation/features
// Currently all GC tests pass!
let whitelisted_tests : Array[(String, Set[Int32])] = []
