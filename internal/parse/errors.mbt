///|
/// Parse error types
#derive(Debug)
pub suberror ParseError {
  UnexpectedEof // Unexpected end of file
  InvalidMagic // Invalid magic number
  UnsupportedVersion // Unsupported version
  InvalidFormat(String) // Invalid format
}

///|
pub impl Show for ParseError with fn output(self, logger) {
  logger.write_string(@debug.to_string(self))
}
