/// Only the transport opening a request may make this guarantee. A
/// disconnect or timeout after that boundary has an unknown outcome.
class RequestNotSent extends StateError {
  RequestNotSent(super.message);

  // A line can need several requests (e.g. a long passage or a correction).
  // Later connection failures say nothing about the previous submission.
  static Future<T> afterSubmission<T>(Future<T> next) async {
    try {
      return await next;
    } on RequestNotSent catch (error) {
      throw StateError(error.message);
    }
  }
}
