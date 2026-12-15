/// Base exception for permissionless library errors.
class PermissionlessException implements Exception {
  /// Creates a [PermissionlessException] with a human-readable [message] and
  /// an optional underlying [cause].
  const PermissionlessException(this.message, [this.cause]);

  /// Human-readable description of the error.
  final String message;

  /// Optional underlying error or object that caused this exception.
  final Object? cause;

  @override
  String toString() {
    if (cause != null) {
      return 'PermissionlessException: $message (cause: $cause)';
    }
    return 'PermissionlessException: $message';
  }
}
