/// Why a reply was judged a static hit. Ordered as the evaluation order.
enum BlockReasonKind {
  keyword,
  goods,
  level,
  mentionPureAt,
  mentionTooManyAt,
  mentionBodyTooShort,
  blacklist,
}

/// One fired rule plus the legacy verdict text it used to be reported as.
final class BlockReasonHit {
  const BlockReasonHit(this.kind, this.legacyText);

  final BlockReasonKind kind;
  final String legacyText;
}
