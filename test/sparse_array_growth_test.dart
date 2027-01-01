import 'dart:collection';

import 'package:sofa_buffers_corelib/sofa_buffers_corelib.dart' as sofab;
import 'package:test/test.dart';

/// Filling an array must not cost O(n²) copies (CORELIB_PLAN §7.2 item 8).
///
/// `List.add` copies in constant time on average. So it is enough that a collector
/// only ever adds, once per slot: every other way to grow the list counts as a copy of
/// all its elements here.
class _CountingList<T> extends ListBase<T> {
  final List<T> _items = [];
  int copied = 0;

  @override
  int get length => _items.length;
  @override
  set length(int n) {
    copied += n;
    _items.length = n;
  }

  @override
  T operator [](int i) => _items[i];
  @override
  void operator []=(int i, T value) => _items[i] = value;
  @override
  void add(T element) {
    copied++;
    _items.add(element);
  }

  @override
  void addAll(Iterable<T> iterable) {
    final before = _items.length;
    _items.addAll(iterable);
    copied += _items.length + before;
  }
}

class _Nothing extends sofab.MessageVisitor {}

void main() {
  const n = 1000, cap = 1 << 20;
  final visitor = _Nothing();

  void check<T>(String name, void Function(int id) Function(List<T> out) of) {
    test('$name adds every slot once', () {
      final dense = _CountingList<T>();
      final at = of(dense);
      for (var id = 0; id < n; id++) {
        at(id);
      }
      expect([dense.length, dense.copied], [n, n], reason: 'every element');

      final sparse = _CountingList<T>();
      of(sparse)(n - 1);
      expect([sparse.length, sparse.copied], [n, n], reason: 'only the last');
    });
  }

  check<sofab.InlineString>('StringSeq', (out) {
    final s = sofab.StringSeq(out, -1, -1, rcap: cap, relemMax: cap);
    return (id) => s.onString(id, 1);
  });
  check<sofab.InlineBytes>('BlobSeq', (out) {
    final s = sofab.BlobSeq(out, -1, -1, rcap: cap, relemMax: cap);
    return (id) => s.onBlob(id, 1);
  });
  check<int>('MessageSeq', (out) {
    final s = sofab.MessageSeq(out, -1, () => 0, (_) => visitor, rcap: cap);
    return (id) => s.onSequenceStart(id);
  });
  check<List<int>>('NestedSeq', (out) {
    final s = sofab.NestedSeq(out, -1, (_) => visitor, rcap: cap);
    return (id) => s.onSequenceStart(id);
  });
  check<sofab.InlineInt64Array>('IntMatrixSeq', (out) {
    final s = sofab.IntMatrixSeq(
      out,
      -1,
      false,
      0,
      255,
      rcap: cap,
      rowCount: -1,
      rowCap: cap,
    );
    return (id) => s.onUnsignedArray(id, 1);
  });
  check<sofab.InlineFloat32Array>('Float32MatrixSeq', (out) {
    final s = sofab.Float32MatrixSeq(
      out,
      -1,
      rcap: cap,
      rowCount: -1,
      rowCap: cap,
    );
    return (id) => s.onFp32Array(id, 1);
  });
  check<sofab.InlineFloat64Array>('Float64MatrixSeq', (out) {
    final s = sofab.Float64MatrixSeq(
      out,
      -1,
      rcap: cap,
      rowCount: -1,
      rowCap: cap,
    );
    return (id) => s.onFp64Array(id, 1);
  });
}
