import 'dart:typed_data';

// The bulk half of writing the canonical NaN (CORELIB_PLAN §4.6, §6.5), for the
// encoder's float array writers. A block of elements is copied here, scanned as
// SIMD vectors, repaired in the rare case that it holds a NaN, and copied on to
// the output buffer as raw bytes.
//
// The detour through a block of our own is what makes the scan cheap. A vector
// view needs 16-byte alignment, which neither the caller's list nor the output
// position guarantees, and a view made per call would be an allocation on the
// encode path. This block is aligned, its views exist already, and a block copy
// between typed lists is a `memmove`. An array of a dozen elements is cheaper
// this way than one `Uint8List` view of the caller's list was.
//
// Statics are per isolate, so this is not shared state across threads. Two
// encoders of one isolate share it safely, one encoding from inside the other's
// flush callback included: a block is filled and emptied within one call that
// writes to a buffer known to have room, so no callback runs in between. An
// element split over two buffers is staged again for the second.

/// The canonical fp32 NaN, the only one that is written (CORELIB_PLAN §4.6).
const int fp32NanBits = 0x7FC00000;

/// The canonical fp64 NaN, the only one that is written (CORELIB_PLAN §4.6).
///
/// Not `double.nan`: that is `0.0 / 0.0`, whose sign bit is set on x86.
const int fp64NanBits = 0x7FF8000000000000;

/// Whether the 32-bit pattern [bits] is a NaN: an all-ones exponent and a
/// mantissa that is not zero, whatever the sign.
@pragma('vm:prefer-inline')
bool isFp32NanBits(int bits) => (bits & 0x7FFFFFFF) > 0x7F800000;

/// The size of the block, and how many elements of either width it holds: a
/// multiple of the sixteen (eight for fp64) that one step of the scan covers.
const int stageBytes = 2048;
const int fp32StageLen = stageBytes >> 2;
const int fp64StageLen = stageBytes >> 3;

final Float32x4List _f32x4 = Float32x4List(fp32StageLen >> 2);
final Float64x2List _f64x2 = Float64x2List.sublistView(_f32x4);
final Float32List _f32 = Float32List.sublistView(_f32x4);
final Float64List _f64 = Float64List.sublistView(_f32x4);
final Uint32List _u32 = Uint32List.sublistView(_f32x4);
final Int64List _i64 = Int64List.sublistView(_f32x4);
final Uint8List _bytes = Uint8List.sublistView(_f32x4);

/// Stages [n] elements of [src], from index [from], each NaN as the canonical
/// one and everything else bit for bit, and copies [size] of their bytes to
/// [dst] at byte [p], leaving out the first [skip].
///
/// [n] is at most [fp32StageLen] and [dst] has room for the bytes. Little-endian
/// hosts only: there the bytes in memory are the bytes on the wire.
@pragma('vm:prefer-inline')
void stageFp32(
  Float32List src,
  int from,
  int n,
  Uint8List dst,
  int p,
  int skip,
  int size,
) {
  _f32.setRange(0, n, src, from);
  final clean = _noFp32Nan(n);
  if (!clean) _repairFp32(n);
  dst.setRange(p, p + size, _bytes, skip);
  if (!clean) _clear();
}

/// The fp64 twin of [stageFp32]; [n] is at most [fp64StageLen].
@pragma('vm:prefer-inline')
void stageFp64(
  Float64List src,
  int from,
  int n,
  Uint8List dst,
  int p,
  int skip,
  int size,
) {
  _f64.setRange(0, n, src, from);
  final clean = _noFp64Nan(n);
  if (!clean) _repairFp64(n);
  dst.setRange(p, p + size, _bytes, skip);
  if (!clean) _clear();
}

/// Whether the first [n] staged fp32 elements hold no NaN.
///
/// They are all added up: a NaN survives every addition, and only a NaN is not
/// equal to itself. Dart has no fast-math mode that could drop that, and it
/// measured less than half the instructions of testing the bits as integers, two
/// elements to a 64-bit word. There is no early exit: the scan is there for
/// blocks without a NaN. `Float32x4.notEqual` would do as well, but compiled by
/// Dart 3.8 it costs many times what the additions do.
///
/// Infinities of both signs, sums that overflow to them included, add up to a
/// NaN too. That costs the block a pass of [_repairFp32], which looks at the
/// bits, and changes no byte.
///
/// The scan reads on to the end of its step of sixteen elements. What lies past
/// [n] is left over from an earlier block and holds no NaN either ([_clear]).
///
/// The bounds checks are off, they cost more than the additions: [n] is at most
/// [fp32StageLen], a multiple of the step, so `i + 3` stays inside the 128
/// vectors. An SDK that does not know the pragma keeps the checks.
@pragma('vm:prefer-inline')
@pragma('vm:unsafe:no-bounds-checks')
bool _noFp32Nan(int n) {
  final s = _f32x4;
  var acc = Float32x4.zero();
  for (var i = 0; i << 2 < n; i += 4) {
    final a = s[i], b = s[i + 1], c = s[i + 2], d = s[i + 3];
    acc = acc + ((a + b) + (c + d));
  }
  final sum = (acc.x + acc.y) + (acc.z + acc.w);
  return sum == sum;
}

/// The fp64 twin of [_noFp32Nan]; [n] is at most [fp64StageLen].
@pragma('vm:prefer-inline')
@pragma('vm:unsafe:no-bounds-checks')
bool _noFp64Nan(int n) {
  final s = _f64x2;
  var acc = Float64x2.zero();
  for (var i = 0; i << 1 < n; i += 4) {
    final a = s[i], b = s[i + 1], c = s[i + 2], d = s[i + 3];
    acc = acc + ((a + b) + (c + d));
  }
  final sum = acc.x + acc.y;
  return sum == sum;
}

@pragma('vm:never-inline')
void _repairFp32(int n) {
  final s = _u32;
  for (var i = 0; i < n; i++) {
    if (isFp32NanBits(s[i])) s[i] = fp32NanBits;
  }
}

@pragma('vm:never-inline')
void _repairFp64(int n) {
  final s = _i64;
  for (var i = 0; i < n; i++) {
    if ((s[i] & 0x7FFFFFFFFFFFFFFF) > 0x7FF0000000000000) s[i] = fp64NanBits;
  }
}

/// Empties the block after one that did not pass its scan, so that no later
/// scan finds it past the end of a shorter block and takes the slow path for it.
@pragma('vm:never-inline')
void _clear() {
  final s = _f32x4;
  final zero = Float32x4.zero();
  for (var i = 0; i < s.length; i++) {
    s[i] = zero;
  }
}
