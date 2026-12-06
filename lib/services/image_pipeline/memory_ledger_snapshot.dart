/// One coherent reading of every byte ledger `ImagePreloadController` owns,
/// for the memory-attribution capture.
///
/// A value object rather than loose getters so the capture cannot mix readings
/// taken at different instants, and so the field set is a stable schema its
/// consumer can parse against.
class MemoryLedgerSnapshot {
  const MemoryLedgerSnapshot({
    required this.decodeInflightBytes,
    required this.retainedPayloadBytes,
    required this.retainedPayloadByteBudget,
    required this.decodeInflightByteBudget,
  });

  /// Bytes charged to queue-1/2 jobs currently running (nominal estimate until
  /// the decode returns, real size afterwards, through the encode).
  final int decodeInflightBytes;

  /// LIVE retained payload bytes -- what the payload cache holds right now.
  /// Not to be confused with [retainedPayloadByteBudget], its ceiling.
  final int retainedPayloadBytes;

  /// The retention tier's payload ceiling.
  final int retainedPayloadByteBudget;

  /// The decode ledger's ceiling, derived from the decode width.
  final int decodeInflightByteBudget;

  @override
  String toString() =>
      'MemoryLedgerSnapshot(decodeInflightBytes: $decodeInflightBytes, '
      'retainedPayloadBytes: $retainedPayloadBytes, '
      'retainedPayloadByteBudget: $retainedPayloadByteBudget, '
      'decodeInflightByteBudget: $decodeInflightByteBudget)';
}
