///|
/// Instance execution return code
#derive(Eq, Debug)
enum RuntimeStatus {
  Running
  Terminated
  Trap
  Returned // Used by native stack approach: callee returned, continue in caller
}

///|
/// Return code from runtime ops (mirrors RuntimeStatus for compatibility).
type ReturnCode = RuntimeStatus
