import 'dart:typed_data';

import 'package:sofa_buffers_corelib/sofa_buffers_corelib.dart' as sofab;
import 'package:test/test.dart';

import 'vector_support.dart';

/// `NaN` is one value with one encoding (CORELIB_PLAN §4.6, §6.5): the encoder
/// writes every NaN as `0x7FC00000` / `0x7FF8000000000000`, the decoder accepts
/// every NaN pattern, and no other float loses a bit.
///
/// The shared vectors carry no NaN — JSON has none — so this suite is what holds
/// the rule. Everything is compared as bytes or as bit patterns, never as a
/// `double`.

const int _nan32 = 0x7FC00000;
const int _nan64 = 0x7FF8000000000000;

/// NaN patterns, one of each kind that a check could miss.
const Map<String, int> _nans32 = {
  'canonical': _nan32,
  'quiet with payload': 0x7FC00001,
  'signaling, smallest payload': 0x7F800001,
  'signaling, largest payload': 0x7FBFFFFF,
  'negative quiet': 0xFFC00000,
  'negative signaling': 0xFF800001,
  'all ones': 0xFFFFFFFF,
};

const Map<String, int> _nans64 = {
  'canonical': _nan64,
  'quiet with payload': 0x7FF8000000000001,
  'signaling, low word only': 0x7FF0000000000001,
  'signaling, top bit of the low word': 0x7FF0000080000000,
  'signaling, high word only': 0x7FF0000100000000,
  'signaling, largest payload': 0x7FF7FFFFFFFFFFFF,
  'negative quiet': 0xFFF8000000000000,
  'negative signaling': 0xFFF0000000000001,
  'all ones': 0xFFFFFFFFFFFFFFFF,
};

/// Floats that are not NaN and must keep every bit, the two infinities (one bit
/// away from a NaN) and both zeroes included.
const List<int> _exact32 = [
  0x00000000, // +0
  0x80000000, // -0
  0x7F800000, // +inf
  0xFF800000, // -inf
  0x00000001, // smallest subnormal
  0x80000001,
  0x7F7FFFFF, // largest finite value
  0xFF7FFFFF,
  0x3FC00000, // 1.5
];

const List<int> _exact64 = [
  0x0000000000000000,
  0x8000000000000000,
  0x7FF0000000000000,
  0xFFF0000000000000,
  0x0000000000000001,
  0x8000000000000001,
  0x7FEFFFFFFFFFFFFF,
  0xFFEFFFFFFFFFFFFF,
  0x3FF8000000000000,
];

Float32List _f32(List<int> bits) =>
    Uint32List.fromList(bits).buffer.asFloat32List();
Float64List _f64(List<int> bits) =>
    Int64List.fromList(bits).buffer.asFloat64List();

List<int> _bits32(TypedData v) => Uint32List.sublistView(v).toList();
List<int> _bits64(TypedData v) => Int64List.sublistView(v).toList();

/// The reference: [bits] as little-endian bytes behind [head], every NaN already
/// replaced in the integers. It shares nothing with the encoder.
String _wire32(List<int> head, List<int> bits) {
  final b = BytesBuilder()..add(head);
  for (final v in bits) {
    final c = _isNan32(v) ? _nan32 : v;
    b.add([for (var s = 0; s < 32; s += 8) (c >> s) & 0xFF]);
  }
  return bytesToHex(b.toBytes());
}

String _wire64(List<int> head, List<int> bits) {
  final b = BytesBuilder()..add(head);
  for (final v in bits) {
    final c = _isNan64(v) ? _nan64 : v;
    b.add([for (var s = 0; s < 64; s += 8) (c >> s) & 0xFF]);
  }
  return bytesToHex(b.toBytes());
}

bool _isNan32(int v) => (v >> 23) & 0xFF == 0xFF && v & 0x7FFFFF != 0;
bool _isNan64(int v) => (v >> 52) & 0x7FF == 0x7FF && v & 0xFFFFFFFFFFFFF != 0;

/// Header of field 1: a scalar is header + `fixlen_word`, an array has the
/// element count (below 2^14 here) in between.
const List<int> _head32 = [0x0A, 0x20];
const List<int> _head64 = [0x0A, 0x41];
List<int> _arrayHead(int n, int word) => [
  0x0D,
  if (n < 0x80) n else ...[(n & 0x7F) | 0x80, n >> 7],
  word,
];

/// The bytes [body] writes: into one large buffer, into a sink-less buffer of
/// exactly the right size, and streamed through small buffers that split
/// elements and blocks at every kind of position. All must agree.
String _encode(void Function(sofab.Encoder e) body) {
  final whole = sofab.Encoder.encodeToBytes(body, bufferSize: 1 << 16);
  final exact = sofab.Encoder.overBuffer(Uint8List(whole.length));
  body(exact);
  expect(bytesToHex(exact.written), bytesToHex(whole), reason: 'exact buffer');
  for (final size in const [1, 2, 3, 5, 7, 8, 11, 33, 64, 250, 2101]) {
    final out = BytesBuilder();
    final enc = sofab.Encoder(out.add, buffer: Uint8List(size));
    body(enc);
    enc.flush();
    expect(
      bytesToHex(out.toBytes()),
      bytesToHex(whole),
      reason: 'a $size-byte streaming buffer must produce the same bytes',
    );
  }
  return bytesToHex(whole);
}

/// Every way a caller can hold an fp32 array, the typed list at an offset that
/// is not a multiple of a vector's size included.
Map<String, List<double>> _holders32(Float32List v) => {
  'Float32List': v,
  'Float32List view': Float32List.sublistView(
    Float32List(v.length + 1)..setRange(1, v.length + 1, v),
    1,
  ),
  'unmodifiable view': v.asUnmodifiableView(),
  'Float64List': Float64List.fromList(v),
  'List<double>': List<double>.of(v),
};

Map<String, List<double>> _holders64(Float64List v) => {
  'Float64List': v,
  'Float64List view': Float64List.sublistView(
    Float64List(v.length + 1)..setRange(1, v.length + 1, v),
    1,
  ),
  'unmodifiable view': v.asUnmodifiableView(),
  'List<double>': List<double>.of(v),
};

/// Collects what a message delivers and can write it out again.
class _Echo extends sofab.MessageVisitor {
  final List<double> f32 = [], f64 = [];
  final List<int> f32Bits = [];
  sofab.InlineFloat32Array? a32;
  sofab.InlineFloat64Array? a64;

  @override
  void onFp32(int id, double v) => f32.add(v);
  @override
  void onFp32Bits(int id, int bits) {
    f32Bits.add(bits);
    super.onFp32Bits(id, bits); // the default bridge, to onFp32
  }

  @override
  void onFp64(int id, double v) => f64.add(v);
  @override
  sofab.InlineFloat32Array? onFp32Array(int id, int count) =>
      a32 = sofab.InlineFloat32Array(count);
  @override
  sofab.InlineFloat64Array? onFp64Array(int id, int count) =>
      a64 = sofab.InlineFloat64Array(count);
}

/// Decodes hand-built [wire] whole and one byte at a time and passes what each
/// delivered to [check].
void _decodeBothWays(List<int> wire, void Function(_Echo v) check) {
  final whole = _Echo();
  expect(
    sofab.Decoder.decode(Uint8List.fromList(wire), whole),
    sofab.DecodeStatus.complete,
  );
  check(whole);

  final fed = _Echo();
  final dec = sofab.Decoder(fed);
  var st = sofab.DecodeStatus.incomplete;
  for (final b in wire) {
    st = dec.feed([b]);
  }
  expect(st, sofab.DecodeStatus.complete);
  check(fed);
}

List<int> _le32(int v) => [for (var s = 0; s < 32; s += 8) (v >> s) & 0xFF];
List<int> _le64(int v) => [for (var s = 0; s < 64; s += 8) (v >> s) & 0xFF];

void main() {
  group('scalar', () {
    test('the canonical bytes themselves', () {
      // Spelled out once, so that the helpers above are pinned to the spec.
      expect(
        _encode((e) => e.writeFp32(1, _f32([0xFF800001])[0])),
        '0a200000c07f',
      );
      expect(
        _encode((e) => e.writeFp64(1, _f64([0xFFF0000000000001])[0])),
        '0a41000000000000f87f',
      );
    });

    _nans32.forEach((name, bits) {
      test('fp32 $name', () {
        final want = _wire32(_head32, [_nan32]);
        expect(_encode((e) => e.writeFp32(1, _f32([bits])[0])), want);
        expect(_encode((e) => e.writeFp32Bits(1, bits)), want);
      });
    });

    _nans64.forEach((name, bits) {
      test('fp64 $name', () {
        final v = _f64([bits])[0];
        expect(_encode((e) => e.writeFp64(1, v)), _wire64(_head64, [_nan64]));
        // The same double handed to the fp32 writer is a NaN there too.
        expect(_encode((e) => e.writeFp32(1, v)), _wire32(_head32, [_nan32]));
      });
    });

    test('the NaNs Dart itself produces', () {
      final zero = double.parse('0');
      for (final v in [double.nan, -double.nan, zero / zero, -(zero / zero)]) {
        expect(_encode((e) => e.writeFp32(1, v)), _wire32(_head32, [_nan32]));
        expect(_encode((e) => e.writeFp64(1, v)), _wire64(_head64, [_nan64]));
      }
    });

    test('writeFp32Bits looks at the low 32 bits only', () {
      expect(
        _encode((e) => e.writeFp32Bits(1, 0x12345678FF800001)),
        _wire32(_head32, [_nan32]),
      );
      expect(
        _encode((e) => e.writeFp32Bits(1, 0x7FFFFFFF3FC00000)),
        _wire32(_head32, [0x3FC00000]),
      );
    });

    test('every other float keeps its bits', () {
      for (final bits in _exact32) {
        final want = _wire32(_head32, [bits]);
        expect(_encode((e) => e.writeFp32(1, _f32([bits])[0])), want);
        expect(_encode((e) => e.writeFp32Bits(1, bits)), want);
      }
      for (final bits in _exact64) {
        expect(
          _encode((e) => e.writeFp64(1, _f64([bits])[0])),
          _wire64(_head64, [bits]),
        );
      }
    });
  });

  group('array element', () {
    void check32(List<int> bits) {
      final want = _wire32(_arrayHead(bits.length, 0x20), bits);
      _holders32(_f32(bits)).forEach((how, v) {
        expect(_encode((e) => e.writeFp32Array(1, v)), want, reason: how);
      });
    }

    void check64(List<int> bits) {
      final want = _wire64(_arrayHead(bits.length, 0x41), bits);
      _holders64(_f64(bits)).forEach((how, v) {
        expect(_encode((e) => e.writeFp64Array(1, v)), want, reason: how);
      });
    }

    test('fp32: every NaN next to every float that keeps its bits', () {
      for (final nan in _nans32.values) {
        check32([nan]);
        check32([..._exact32, nan, ..._exact32]);
        check32([nan, ..._exact32, nan]);
      }
      check32([for (final nan in _nans32.values) nan]);
      check32(_exact32);
    });

    test('fp64: every NaN next to every float that keeps its bits', () {
      for (final nan in _nans64.values) {
        check64([nan]);
        check64([..._exact64, nan, ..._exact64]);
        check64([nan, ..._exact64, nan]);
      }
      check64([for (final nan in _nans64.values) nan]);
      check64(_exact64);
    });

    // The writers take short arrays one element at a time and longer ones in
    // blocks, so a NaN goes to every position of the lengths around the change,
    // and to the edges of a block in arrays that need several.
    test('a single NaN at every position of a short array', () {
      for (var n = 1; n <= 20; n++) {
        for (var at = 0; at < n; at++) {
          final f32 = Uint32List(n)..fillRange(0, n, 0x3FC00000);
          final f64 = Int64List(n)..fillRange(0, n, 0x3FF8000000000000);
          f32[at] = 0xFF800001;
          f64[at] = 0x7FF0000000000001;
          expect(
            bytesToHex(
              sofab.Encoder.encodeToBytes(
                (e) => e.writeFp32Array(1, f32.buffer.asFloat32List()),
              ),
            ),
            _wire32(_arrayHead(n, 0x20), f32),
            reason: 'fp32, element $at of $n',
          );
          expect(
            bytesToHex(
              sofab.Encoder.encodeToBytes(
                (e) => e.writeFp64Array(1, f64.buffer.asFloat64List()),
              ),
            ),
            _wire64(_arrayHead(n, 0x41), f64),
            reason: 'fp64, element $at of $n',
          );
        }
      }
    });

    test('a long array, with and without NaNs', () {
      const n = 1100;
      final f32 = [for (var i = 0; i < n; i++) 0x3F800000 + i * 8191];
      final f64 = [for (var i = 0; i < n; i++) 0x3FF0000000000000 + i * 8191];
      check32(f32);
      check64(f64);
      for (final at in const [0, 127, 128, 511, 512, 1023, 1024, n - 1]) {
        check32([...f32]..[at] = 0x7F800001);
        check64([...f64]..[at] = 0x7FF0000000000001);
      }
      f32[3] = f32[700] = 0xFFC00000;
      f64[3] = f64[700] = 0xFFF8000000000000;
      f32[4] = 0x7F800000;
      f64[4] = 0xFFF0000000000000;
      check32(f32);
      check64(f64);
    });

    // An array longer than 2 KiB is scanned in place, 128 fp32 or 64 fp64
    // elements at a time and in vectors that start on a 16-byte boundary. So the
    // NaN goes to the edges of those steps in lists that start at every offset
    // from such a boundary.
    test('a single NaN in a long array at every alignment', () {
      const at = [0, 1, 2, 3, 4, 62, 63, 64, 65, 66, 126, 127, 128, 129];
      for (final n in const [255, 256, 257, 511, 512, 513, 514, 515, 540]) {
        for (var skip = 0; skip < 4; skip++) {
          final b32 = Uint32List(skip + n)..fillRange(0, skip + n, 0x3FC00000);
          final b64 = Int64List(skip + n)
            ..fillRange(0, skip + n, 0x3FF8000000000000);
          final v32 = Float32List.sublistView(b32, skip);
          final v64 = Float64List.sublistView(b64, skip);
          final buf = Uint8List(n * 8 + 8);
          final enc = sofab.Encoder.overBuffer(buf);
          for (final k in {...at, for (final a in at) n - 1 - a}) {
            b32[skip + k] = 0xFF800001;
            b64[skip + k] = 0x7FF0000000000001;
            enc
              ..reset()
              ..writeFp32Array(1, v32);
            expect(
              bytesToHex(enc.written),
              _wire32(_arrayHead(n, 0x20), Uint32List.sublistView(b32, skip)),
              reason: 'fp32, element $k of $n, offset $skip',
            );
            enc
              ..reset()
              ..writeFp64Array(1, v64);
            expect(
              bytesToHex(enc.written),
              _wire64(_arrayHead(n, 0x41), Int64List.sublistView(b64, skip)),
              reason: 'fp64, element $k of $n, offset $skip',
            );
            b32[skip + k] = 0x3FC00000;
            b64[skip + k] = 0x3FF8000000000000;
          }
        }
      }
    });

    test('a long array of infinities, of one sign and of both, and of floats '
        'whose sum overflows', () {
      for (final n in const [30, 700]) {
        for (final (a32, b32, a64, b64) in const [
          (0x7F800000, 0x7F800000, 0x7FF0000000000000, 0x7FF0000000000000),
          (0x7F800000, 0xFF800000, 0x7FF0000000000000, 0xFFF0000000000000),
          (0x7F7FFFFF, 0xFF7FFFFF, 0x7FEFFFFFFFFFFFFF, 0xFFEFFFFFFFFFFFFF),
          (0x80000000, 0x80000001, 0x8000000000000000, 0x8000000000000001),
        ]) {
          final f32 = [for (var i = 0; i < n; i++) i & 16 == 0 ? a32 : b32];
          final f64 = [for (var i = 0; i < n; i++) i & 16 == 0 ? a64 : b64];
          check32(f32);
          check64(f64);
          check32(f32..[n - 2] = 0x7FBFFFFF);
          check64(f64..[n - 2] = 0x7FF7FFFFFFFFFFFF);
        }
      }
    });

    test('an array so long that the steps of its scan grow', () {
      // One bit of an int for each step of the scan: past 63 of them they are
      // made longer.
      const n = 16100;
      final buf = Uint8List(n * 8 + 8);
      final enc = sofab.Encoder.overBuffer(buf);
      for (final len in const [4032, 4033, 8064, 8065, 16100]) {
        for (final at in {0, 4031, 4032, 8063, 8064, len - 1}) {
          final f32 = Uint32List(len)..fillRange(0, len, 0x3FC00000);
          final f64 = Int64List(len)..fillRange(0, len, 0x3FF8000000000000);
          if (at < len) f32[at] = f64[at] = -1;
          enc
            ..reset()
            ..writeFp32Array(1, Float32List.sublistView(f32));
          expect(
            bytesToHex(enc.written),
            _wire32(_arrayHead(len, 0x20), f32),
            reason: 'fp32, element $at of $len',
          );
          enc
            ..reset()
            ..writeFp64Array(1, Float64List.sublistView(f64));
          expect(
            bytesToHex(enc.written),
            _wire64(_arrayHead(len, 0x41), f64),
            reason: 'fp64, element $at of $len',
          );
        }
      }
    });

    test('a list that lies in the output buffer, ahead of the writer', () {
      for (final n in const [40, 900]) {
        final mem = Uint8List(n * 8 + 64);
        final f32 = [for (var i = 0; i < n; i++) 0x3F800000 + i];
        final f64 = [for (var i = 0; i < n; i++) 0x3FF0000000000000 + i];
        for (var i = 5; i < n; i += 97) {
          f32[i] = 0x7F800001;
          f64[i] = 0x7FF0000000000001;
        }
        final enc = sofab.Encoder.overBuffer(mem);
        Uint32List.view(mem.buffer, 16, n).setAll(0, f32);
        enc.writeFp32Array(1, Float32List.view(mem.buffer, 16, n));
        expect(bytesToHex(enc.written), _wire32(_arrayHead(n, 0x20), f32));
        enc.reset();
        Int64List.view(mem.buffer, 16, n).setAll(0, f64);
        enc.writeFp64Array(1, Float64List.view(mem.buffer, 16, n));
        expect(bytesToHex(enc.written), _wire64(_arrayHead(n, 0x41), f64));
      }
    });

    test('an array after one that held a NaN', () {
      final nan32 = _f32(List.filled(40, 0x7F800001));
      final nan64 = _f64(List.filled(40, 0x7FF0000000000001));
      for (final n in const [6, 7, 9, 13, 17, 41]) {
        final a = [for (var i = 0; i < n; i++) _exact32[i % 9]];
        final b = [for (var i = 0; i < n; i++) _exact64[i % 9]];
        final wire = sofab.Encoder.encodeToBytes((e) {
          e.writeFp32Array(1, nan32);
          e.writeFp64Array(1, nan64);
          e.writeFp32Array(1, _f32(a));
          e.writeFp64Array(1, _f64(b));
        });
        final tail =
            _wire32(_arrayHead(n, 0x20), a) + _wire64(_arrayHead(n, 0x41), b);
        expect(bytesToHex(wire), endsWith(tail), reason: '$n elements');
      }
    });

    test(
      'a NaN past the count is not written, and the list is not touched',
      () {
        final f32 = _f32([0x3FC00000, 0x7F800001, 0xFFC00000]);
        final f64 = _f64([0x3FF8000000000000, 0x7FF0000000000001, -1]);
        expect(
          _encode((e) => e.writeFp32Array(1, f32, 2)),
          _wire32(_arrayHead(2, 0x20), [0x3FC00000, 0x7F800001]),
        );
        expect(
          _encode((e) => e.writeFp64Array(1, f64, 2)),
          _wire64(_arrayHead(2, 0x41), [
            0x3FF8000000000000,
            0x7FF0000000000001,
          ]),
        );
        expect(_bits32(f32), [0x3FC00000, 0x7F800001, 0xFFC00000]);
        expect(_bits64(f64), [0x3FF8000000000000, 0x7FF0000000000001, -1]);
      },
    );

    test('an encoder used inside the flush callback of another', () {
      // The two share the block float arrays are checked in, and the callback
      // may run between two halves of an element. Every buffer is a new one, at
      // an offset that splits the elements at changing positions.
      final a = [for (var i = 0; i < 300; i++) 0x3F800000 + i];
      final b = [for (var i = 0; i < 300; i++) 0x3FF0000000000000 + i];
      for (var i = 7; i < 300; i += 10) {
        a[i] = 0x7F800001;
        b[i] = 0x7FF0000000000001;
      }
      final inner = _f32([...List.filled(30, 0x40000000), 0xFFC00000]);
      final innerWant = _wire32(_arrayHead(31, 0x20), _bits32(inner));
      final out = BytesBuilder();
      var flushes = 0;
      late final sofab.Encoder enc;
      enc = sofab.Encoder((chunk) {
        out.add(chunk);
        final got = sofab.Encoder.encodeToBytes(
          (e) => e.writeFp32Array(1, inner),
        );
        expect(bytesToHex(got), innerWant);
        final offset = flushes++ % 9;
        enc.installBuffer(Uint8List(offset + 101), offset: offset);
      }, buffer: Uint8List(101));
      enc.writeFp32Array(1, _f32(a));
      enc.writeFp64Array(1, _f64(b));
      enc.flush();
      expect(
        bytesToHex(out.toBytes()),
        _wire32(_arrayHead(300, 0x20), a) + _wire64(_arrayHead(300, 0x41), b),
      );
    });

    test('a buffer without a sink still reports that it is full', () {
      for (final n in const [2, 10, 600]) {
        for (final (int width, void Function(sofab.Encoder) body) in [
          (4, (e) => e.writeFp32Array(1, Float32List(n))),
          (8, (e) => e.writeFp64Array(1, Float64List(n))),
        ]) {
          final size = _arrayHead(n, 0).length + n * width;
          expect(
            () => body(sofab.Encoder.overBuffer(Uint8List(size - 1))),
            throwsA(
              isA<sofab.SofabException>().having(
                (e) => e.code,
                'code',
                sofab.SofabError.bufferFull,
              ),
            ),
          );
        }
      }
    });
  });

  // Hand-built wire bytes: the encoder can no longer produce these patterns.
  group('decode, then re-encode', () {
    _nans32.forEach((name, bits) {
      test('fp32 $name', () {
        _decodeBothWays([..._head32, ..._le32(bits)], (v) {
          expect(v.f32.single.isNaN, isTrue);
          expect(v.f32Bits.single, bits, reason: 'the bits as received');
          final want = _wire32(_head32, [_nan32]);
          expect(_encode((e) => e.writeFp32(1, v.f32.single)), want);
          expect(_encode((e) => e.writeFp32Bits(1, v.f32Bits.single)), want);
        });
        final elems = [0x80000000, bits, 0x7F800000];
        _decodeBothWays(
          [..._arrayHead(3, 0x20), for (final b in elems) ..._le32(b)],
          (v) {
            expect(v.a32![1].isNaN, isTrue);
            expect(_bits32(v.a32!.storage)[0], 0x80000000);
            expect(_bits32(v.a32!.storage)[2], 0x7F800000);
            expect(
              _encode((e) => e.writeFp32Array(1, v.a32!.storage)),
              _wire32(_arrayHead(3, 0x20), elems),
            );
          },
        );
      });
    });

    _nans64.forEach((name, bits) {
      test('fp64 $name', () {
        _decodeBothWays([..._head64, ..._le64(bits)], (v) {
          expect(v.f64.single.isNaN, isTrue);
          expect(
            _encode((e) => e.writeFp64(1, v.f64.single)),
            _wire64(_head64, [_nan64]),
          );
        });
        final elems = [0x8000000000000000, bits, 0x7FF0000000000000];
        _decodeBothWays(
          [..._arrayHead(3, 0x41), for (final b in elems) ..._le64(b)],
          (v) {
            expect(v.a64![1].isNaN, isTrue);
            expect(_bits64(v.a64!.storage)[0], 0x8000000000000000);
            expect(_bits64(v.a64!.storage)[2], 0x7FF0000000000000);
            expect(
              _encode((e) => e.writeFp64Array(1, v.a64!.storage)),
              _wire64(_arrayHead(3, 0x41), elems),
            );
          },
        );
      });
    });
  });
}
