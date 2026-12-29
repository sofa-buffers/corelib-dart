import 'dart:typed_data';

// The bulk half of writing the canonical NaN (CORELIB_PLAN §4.6, §6.5), for the
// encoder's float array writers. There are two ways to look for a NaN with SIMD
// vectors, and the size of the array decides which one is cheaper.
//
// A short array is copied into a block of our own, scanned and repaired there,
// and copied on to the output buffer. The block is aligned for vectors and its
// views exist already, so nothing is allocated.
//
// A long array is scanned where it lies ([fp32NanBlocks]), through a view of the
// caller's list, and copied once. Making the two views costs about as much as
// copying two kilobytes a second time. The scan names the blocks that hold a NaN,
// and only those are repaired, in the copy.
//
// Statics are per isolate, so the block is not shared state across threads. Two
// encoders of one isolate share it safely, one encoding from inside the other's
// flush callback included: a block is filled and emptied within one call that
// writes to a buffer known to have room, so no callback runs in between.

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
final Uint8List _bytes = Uint8List.sublistView(_f32x4);

/// Copies the first [n] elements of [src] to [dst] at byte [p], each NaN as the
/// canonical one and everything else bit for bit.
///
/// [n] is at most [fp32StageLen] and [dst] has room for the bytes. Little-endian
/// hosts only: there the bytes in memory are the bytes on the wire.
@pragma('vm:prefer-inline')
void stageFp32(Float32List src, int n, Uint8List dst, int p) {
  _f32.setRange(0, n, src);
  dst.setRange(p, p + n * 4, _bytes);
  if (!_noFp32Nan(0, n)) _repairFp32(dst, p, n);
}

/// The fp64 twin of [stageFp32]; [n] is at most [fp64StageLen].
@pragma('vm:prefer-inline')
void stageFp64(Float64List src, int n, Uint8List dst, int p) {
  _f64.setRange(0, n, src);
  dst.setRange(p, p + n * 8, _bytes);
  if (!_noFp64Nan(0, n)) _repairFp64(dst, p, n);
}

/// Whether the staged fp32 elements `from..to` hold no NaN.
///
/// They are all added up: a NaN survives every addition, and only a NaN is not
/// equal to itself. Dart has no fast-math mode that could drop that. There is no
/// early exit: the scan is there for arrays without a NaN.
///
/// Infinities of both signs, sums that overflow to them included, add up to a
/// NaN too. That costs the block a pass of [_repairFp32], which looks at the
/// elements one by one, and changes no byte.
///
/// The scan reads on to the end of its step of sixteen elements. What lies past
/// [to] is left over from an earlier block and holds no NaN, because the repair
/// takes them out of the block.
///
/// The bounds checks are off, they cost more than the additions: [from] is a
/// multiple of sixteen and [to] at most [fp32StageLen], another one, so `i + 3`
/// stays inside the block. An SDK that does not know the pragma keeps the
/// checks.
@pragma('vm:prefer-inline')
@pragma('vm:unsafe:no-bounds-checks')
bool _noFp32Nan(int from, int to) {
  final s = _f32x4;
  var acc = Float32x4.zero();
  for (var i = from >> 2; i << 2 < to; i += 4) {
    final a = s[i], b = s[i + 1], c = s[i + 2], d = s[i + 3];
    acc = acc + ((a + b) + (c + d));
  }
  final sum = (acc.x + acc.y) + (acc.z + acc.w);
  return sum == sum;
}

/// The fp64 twin of [_noFp32Nan]; [from] is a multiple of eight.
@pragma('vm:prefer-inline')
@pragma('vm:unsafe:no-bounds-checks')
bool _noFp64Nan(int from, int to) {
  final s = _f64x2;
  var acc = Float64x2.zero();
  for (var i = from >> 1; i << 1 < to; i += 4) {
    final a = s[i], b = s[i + 1], c = s[i + 2], d = s[i + 3];
    acc = acc + ((a + b) + (c + d));
  }
  final sum = acc.x + acc.y;
  return sum == sum;
}

/// Finds the NaNs among the first [n] elements of [src] where they lie, block by
/// block: bit b of the result is set if block b may hold one, and is 0 only if it
/// holds none. Without a NaN a bit is set only where infinities of both signs, or
/// sums that overflow, come in (see [_noFp32Nan]). [n] is at least 3.
///
/// The vectors of a block may start up to three elements after its first one, and
/// then reach as far into the next: [fp32CleanEnd] allows for that.
@pragma('vm:never-inline')
@pragma('vm:unsafe:no-bounds-checks')
int fp32NanBlocks(Float32List src, int n) {
  RangeError.checkValidRange(0, n, src.length);
  final shift = _blockShift(n, 7);
  // A vector view has to start on a 16-byte boundary.
  final head = -(src.offsetInBytes >> 2) & 3;
  final end = (n - head) >> 2;
  final v = Float32x4List.view(src.buffer, src.offsetInBytes + head * 4, end);
  var blocks = 0;
  for (var from = 0; from < end;) {
    final block = from << 2 >> shift;
    var to = from + (1 << (shift - 2));
    if (to > end) to = end;
    var a = Float32x4.zero(), b = a, c = a, d = a;
    var i = from;
    for (; i + 8 <= to; i += 8) {
      a = a + (v[i] + v[i + 1]);
      b = b + (v[i + 2] + v[i + 3]);
      c = c + (v[i + 4] + v[i + 5]);
      d = d + (v[i + 6] + v[i + 7]);
    }
    for (; i < to; i++) {
      a = a + v[i];
    }
    a = (a + b) + (c + d);
    final sum = (a.x + a.y) + (a.z + a.w);
    if (sum != sum) blocks |= 1 << block;
    from = to;
  }
  // The few elements outside the vectors.
  for (var k = 0; k < head; k++) {
    if (src[k] != src[k]) blocks |= 1;
  }
  for (var k = head + (end << 2); k < n; k++) {
    if (src[k] != src[k]) blocks |= 1 << (k >> shift);
  }
  return blocks;
}

/// The fp64 twin of [fp32NanBlocks]; [n] is at least 1.
@pragma('vm:never-inline')
@pragma('vm:unsafe:no-bounds-checks')
int fp64NanBlocks(Float64List src, int n) {
  RangeError.checkValidRange(0, n, src.length);
  final shift = _blockShift(n, 6);
  // A vector view has to start on a 16-byte boundary.
  final head = (src.offsetInBytes >> 3) & 1;
  final end = (n - head) >> 1;
  final v = Float64x2List.view(src.buffer, src.offsetInBytes + head * 8, end);
  var blocks = 0;
  for (var from = 0; from < end;) {
    final block = from << 1 >> shift;
    var to = from + (1 << (shift - 1));
    if (to > end) to = end;
    var a = Float64x2.zero(), b = a, c = a, d = a;
    var i = from;
    for (; i + 8 <= to; i += 8) {
      a = a + (v[i] + v[i + 1]);
      b = b + (v[i + 2] + v[i + 3]);
      c = c + (v[i + 4] + v[i + 5]);
      d = d + (v[i + 6] + v[i + 7]);
    }
    for (; i < to; i++) {
      a = a + v[i];
    }
    a = (a + b) + (c + d);
    final sum = a.x + a.y;
    if (sum != sum) blocks |= 1 << block;
    from = to;
  }
  // The few elements outside the vectors.
  for (var k = 0; k < head; k++) {
    if (src[k] != src[k]) blocks |= 1;
  }
  for (var k = head + (end << 1); k < n; k++) {
    if (src[k] != src[k]) blocks |= 1 << (k >> shift);
  }
  return blocks;
}

/// The size of a block of [n] elements as a power of two: 512 bytes, or as much
/// more as it takes for the numbers of all blocks to fit in the bits of an `int`.
@pragma('vm:prefer-inline')
int _blockShift(int n, int smallest) {
  var shift = smallest;
  while ((n - 1) >> shift > 62) {
    shift++;
  }
  return shift;
}

/// The end of the elements from [k] on that hold no NaN, going by the [blocks]
/// that [fp32NanBlocks] named among [n] elements. It is [k] itself if that one
/// lies in a named block.
int fp32CleanEnd(int blocks, int n, int k) =>
    _cleanEnd(blocks, n, k, _blockShift(n, 7), 3);

/// The fp64 twin of [fp32CleanEnd].
int fp64CleanEnd(int blocks, int n, int k) =>
    _cleanEnd(blocks, n, k, _blockShift(n, 6), 1);

/// [reach] is how many elements of the next block the vectors of one may cover.
@pragma('vm:prefer-inline')
int _cleanEnd(int blocks, int n, int k, int shift, int reach) {
  for (var b = (k < reach ? 0 : k - reach) >> shift; b << shift < n; b++) {
    if ((blocks >> b) & 1 == 0) continue;
    final start = b << shift;
    return start > k ? start : k;
  }
  return n;
}

/// Makes every NaN among the [n] fp32 elements that lie in [dst] from byte [p]
/// on the canonical one. [n] is at most [fp32StageLen]. Little-endian hosts only.
void repairFp32At(Uint8List dst, int p, int n) {
  _bytes.setRange(0, n * 4, dst, p);
  if (!_noFp32Nan(0, n)) _repairFp32(dst, p, n);
}

/// The fp64 twin of [repairFp32At]; [n] is at most [fp64StageLen].
void repairFp64At(Uint8List dst, int p, int n) {
  _bytes.setRange(0, n * 8, dst, p);
  if (!_noFp64Nan(0, n)) _repairFp64(dst, p, n);
}

/// Writes the canonical NaN to [dst], where the first [n] elements of the block
/// lie from byte [p] on, in the place of every NaN among them.
///
/// Every NaN and every infinity is taken out of the block, so that no later scan
/// finds it past the end of a shorter array and takes this slow path for it.
/// Only those two are not zero when subtracted from themselves.
@pragma('vm:never-inline')
void _repairFp32(Uint8List dst, int p, int n) {
  final s = _f32;
  for (var from = 0; from < n; from += 16) {
    final to = from + 16 < n ? from + 16 : n;
    if (_noFp32Nan(from, to)) continue;
    for (var i = from; i < to; i++) {
      final v = s[i];
      if (v - v == 0) continue;
      s[i] = 0;
      if (v != v) {
        final q = p + i * 4;
        dst[q] = 0;
        dst[q + 1] = 0;
        dst[q + 2] = 0xC0;
        dst[q + 3] = 0x7F;
      }
    }
  }
}

/// The fp64 twin of [_repairFp32].
@pragma('vm:never-inline')
void _repairFp64(Uint8List dst, int p, int n) {
  final s = _f64;
  for (var from = 0; from < n; from += 8) {
    final to = from + 8 < n ? from + 8 : n;
    if (_noFp64Nan(from, to)) continue;
    for (var i = from; i < to; i++) {
      final v = s[i];
      if (v - v == 0) continue;
      s[i] = 0;
      if (v != v) {
        final q = p + i * 8;
        dst.fillRange(q, q + 6, 0);
        dst[q + 6] = 0xF8;
        dst[q + 7] = 0x7F;
      }
    }
  }
}
