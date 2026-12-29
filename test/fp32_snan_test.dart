import 'dart:typed_data';

import 'package:sofa_buffers_corelib/sofa_buffers_corelib.dart' as sofab;
import 'package:test/test.dart';

import 'vector_support.dart';

/// The fp32 signaling NaN, whose "is-quiet" bit a 64-bit Dart `double` sets.
///
/// The encoder writes it, like every NaN, as the canonical `0x7FC00000`
/// (CORELIB_PLAN §4.6); the decoder accepts it and hands `onFp32Bits` the
/// pattern as received. Its history is the SofaBuffers Crucible finding F-0031,
/// where `0x7F800001` became `0x7FC00001`: neither the bits received nor the
/// canonical ones. `canonical_nan_test.dart` covers the rule for every NaN.

/// Captures the raw 32-bit pattern of every fp32 field, descending sequences.
class _BitVisitor extends sofab.MessageVisitor {
  final List<int> bits = <int>[];
  @override
  void onFp32Bits(int id, int b) => bits.add(b);
  @override
  sofab.MessageVisitor? onSequenceStart(int id) => this;
}

/// A consumer that only knows the legacy `double` API (must keep working).
class _DoubleVisitor extends sofab.MessageVisitor {
  final List<double> values = <double>[];
  @override
  void onFp32(int id, double v) => values.add(v);
}

/// Decodes the fp32 array into an exactly-sized destination, whose `Float32List`
/// storage holds the raw bits.
class _ArrayVisitor extends sofab.MessageVisitor {
  sofab.InlineFloat32Array? _dest;
  Float32List? get arr => _dest?.storage;
  @override
  sofab.InlineFloat32Array? onFp32Array(int id, int count) =>
      _dest = sofab.InlineFloat32Array(count);
}

/// A message whose field 1 is an fp32 with the pattern [bits], built by hand:
/// the encoder writes no NaN but the canonical one.
Uint8List _wireOfBits(int bits) => Uint8List.fromList([
  0x0a, // id 1, fixlen
  0x20, // (4<<3)|fp32
  for (var s = 0; s < 32; s += 8) (bits >> s) & 0xFF,
]);

/// Decodes [bits] and re-encodes what arrived through the raw-bits writer.
int _reencodeBits(int bits) {
  final v = _BitVisitor();
  expect(
    sofab.Decoder.decode(_wireOfBits(bits), v),
    sofab.DecodeStatus.complete,
  );
  expect(v.bits.single, bits, reason: 'delivered as received');
  final re = sofab.Encoder.encodeToBytes((e) => e.writeFp32Bits(1, v.bits[0]));
  return ByteData.sublistView(re).getUint32(2, Endian.little);
}

void main() {
  test('writeFp32Bits writes 0x7F800001 as the canonical NaN', () {
    final wire = sofab.Encoder.encodeToBytes(
      (e) => e.writeFp32Bits(1, 0x7F800001),
    );
    // header id1 fixlen (0x0a), fixlen_word (4<<3)|fp32 (0x20), 00 00 c0 7f.
    expect(bytesToHex(wire), '0a200000c07f');
  });

  test('signaling NaN 0x7F800001 is canonical after decode → re-encode', () {
    expect(_reencodeBits(0x7F800001), 0x7FC00000);
  });

  test('assorted NaN payloads all re-encode as the canonical NaN', () {
    for (final bits in const [
      0x7F800001, // fp32 signaling NaN (the F-0031 case)
      0x7FBFFFFF, // largest-payload signaling NaN
      0x7FC00001, // quiet NaN, same payload
      0xFFC00000, // negative quiet NaN
      0xFF800001, // negative signaling NaN
    ]) {
      expect(
        _reencodeBits(bits),
        0x7FC00000,
        reason: '0x${bits.toRadixString(16)} must be normalized',
      );
    }
  });

  test(
    'streaming feed delivers the signaling NaN too (chunked, one byte at a time)',
    () {
      final wire = _wireOfBits(0x7F800001);
      final v = _BitVisitor();
      final dec = sofab.Decoder(v);
      var status = sofab.DecodeStatus.complete;
      for (final b in wire) {
        status = dec.feed([b]);
      }
      expect(status, sofab.DecodeStatus.complete);
      expect(v.bits.single, 0x7F800001);
    },
  );

  test('writeFp32Bits splits its four bytes across a flush', () {
    // The encode-side twin of the test above, and the intersection of two
    // obligations: §5.1 says every atomic unit — an `fp32` value included —
    // splits across a flush, since MIN_OUTPUT_BUFFER is 1 here; §4.6 says every
    // NaN is written as the canonical one. Together they mean the split path
    // has to move the same four bytes the contiguous path does. It is a
    // separate code path (a scratch-buffer write, not a direct one), reached
    // only when the value straddles the end of the buffer, so it needs a buffer
    // small enough to make that happen.
    final oneShot = sofab.Encoder.encodeToBytes(
      (e) => e.writeFp32Bits(1, 0x7F800001),
    );
    for (final size in const [1, 2, 3, 4, 5]) {
      final out = BytesBuilder();
      final enc = sofab.Encoder(out.add, buffer: Uint8List(size));
      enc.writeFp32Bits(1, 0x7F800001);
      enc.flush();
      expect(
        bytesToHex(out.toBytes()),
        bytesToHex(oneShot),
        reason: 'a $size-byte streaming buffer must produce the same bytes',
      );
      final v = _BitVisitor();
      expect(
        sofab.Decoder.decode(out.toBytes(), v),
        sofab.DecodeStatus.complete,
      );
      expect(v.bits.single, 0x7FC00000, reason: 'buffer size $size');
    }
  });

  test('an fp32 sNaN array splits across a flush too', () {
    // Same obligation one level down: an array *element* is an atomic unit as
    // well, so a tiny buffer must normalize an element it has to split.
    final arr = Float32List(2);
    arr.buffer.asUint32List(arr.offsetInBytes, 2)
      ..[0] = 0x7F800001
      ..[1] = 0xFF800001;
    final oneShot = sofab.Encoder.encodeToBytes(
      (e) => e.writeFp32Array(1, arr),
    );
    expect(bytesToHex(oneShot), '0d02200000c07f0000c07f');
    for (final size in const [1, 3, 6]) {
      final out = BytesBuilder();
      final enc = sofab.Encoder(out.add, buffer: Uint8List(size));
      enc.writeFp32Array(1, arr);
      enc.flush();
      expect(
        bytesToHex(out.toBytes()),
        bytesToHex(oneShot),
        reason: 'a $size-byte streaming buffer must produce the same bytes',
      );
    }
  });

  test('F-0031 reproduce message: nested.f32 = 0x7F800001 is delivered', () {
    // The exact wire from the issue: a sequence carrying an fp32 sNaN.
    final wire = hexToBytes('5602200100807f07a606560707c60c07ce0c07');
    final v = _BitVisitor();
    expect(sofab.Decoder.decode(wire, v), sofab.DecodeStatus.complete);
    expect(v.bits, contains(0x7F800001));
  });

  test(
    'a normal (finite) fp32 value is delivered as a double, not via bits',
    () {
      // Hot path unchanged: non-NaN values never route through onFp32Bits.
      final wire = sofab.Encoder.encodeToBytes((e) => e.writeFp32(1, 1.5));
      final bitV = _BitVisitor();
      final dblV = _DoubleVisitor();
      expect(sofab.Decoder.decode(wire, bitV), sofab.DecodeStatus.complete);
      expect(sofab.Decoder.decode(wire, dblV), sofab.DecodeStatus.complete);
      expect(bitV.bits, isEmpty);
      expect(dblV.values, [1.5]);
    },
  );

  test(
    'a legacy double-only consumer still receives the NaN (via the default bridge)',
    () {
      final wire = _wireOfBits(0x7F800001);
      final v = _DoubleVisitor();
      expect(sofab.Decoder.decode(wire, v), sofab.DecodeStatus.complete);
      expect(v.values.single.isNaN, isTrue);
    },
  );

  // --- fp32 arrays: a Float32List carries raw 32-bit elements, so any NaN can
  // reach the writer, which must still write the canonical one (§4.6). --------

  Float32List f32ListOfBits(List<int> bits) {
    final arr = Float32List(bits.length);
    final asBits = arr.buffer.asUint32List(arr.offsetInBytes, bits.length);
    for (var i = 0; i < bits.length; i++) {
      asBits[i] = bits[i];
    }
    return arr;
  }

  List<int> bitsOf(Float32List arr) =>
      arr.buffer.asUint32List(arr.offsetInBytes, arr.length).toList();

  test(
    'writeFp32Array emits Float32List element bytes, each sNaN canonical',
    () {
      final arr = f32ListOfBits([0x7F800001, 0x3F800000, 0xFF800001]);
      final wire = sofab.Encoder.encodeToBytes((e) => e.writeFp32Array(1, arr));
      // header id1 array-fixlen (0x0d), count 3, word (4<<3)|fp32 (0x20), then
      // 3×4 LE bytes: 0000c07f | 0000803f | 0000c07f.
      expect(
        bytesToHex(wire),
        '0d0320'
        '0000c07f'
        '0000803f'
        '0000c07f',
      );
    },
  );

  /// The array [bits] as a message, built by hand.
  Uint8List arrayWire(List<int> bits) => Uint8List.fromList([
    0x0d,
    bits.length,
    0x20,
    for (final b in bits)
      for (var s = 0; s < 32; s += 8) (b >> s) & 0xFF,
  ]);

  test('fp32 array of NaNs decodes and re-encodes canonical (contiguous)', () {
    final bits = [0x7F800001, 0x7FC00001, 0xFF800001, 0x7FBFFFFF];
    final v = _ArrayVisitor();
    expect(
      sofab.Decoder.decode(arrayWire(bits), v),
      sofab.DecodeStatus.complete,
    );
    expect(bitsOf(v.arr!), bits, reason: 'delivered as received');
    // And the delivered list re-encodes with one encoding for all of them.
    final re = sofab.Encoder.encodeToBytes((e) => e.writeFp32Array(1, v.arr!));
    expect(
      bytesToHex(re),
      bytesToHex(arrayWire(List.filled(bits.length, 0x7FC00000))),
    );
  });

  test(
    'fp32 array of NaNs is delivered through the streaming path too (chunked)',
    () {
      final bits = [0x7F800001, 0xFF800001];
      final v = _ArrayVisitor();
      final dec = sofab.Decoder(v);
      for (final b in arrayWire(bits)) {
        dec.feed([b]);
      }
      expect(bitsOf(v.arr!), bits);
    },
  );

  test(
    'a plain List<double> fp32 array still encodes (no Float32List fast path)',
    () {
      // Non-Float32List input has no raw 32-bit storage; it goes through the
      // per-element path and must still produce correct bytes for finite values.
      final wire = sofab.Encoder.encodeToBytes(
        (e) => e.writeFp32Array(1, <double>[1.5, 2.0]),
      );
      final v = _ArrayVisitor();
      expect(sofab.Decoder.decode(wire, v), sofab.DecodeStatus.complete);
      expect(v.arr!.toList(), [1.5, 2.0]);
    },
  );
}
