<p align="center"><img src="assets/sofabuffers_logo.png" alt="SofaBuffers" height="140"></p>

# SofaBuffers

<b>Structured Objects For Anyone</b><br>
<i>... so optimized, feels amazing.</i>

[Would you like to know more?](https://github.com/sofa-buffers)

## SofaBuffers Dart library

[![CI](https://github.com/sofa-buffers/corelib-dart/actions/workflows/ci.yml/badge.svg)](https://github.com/sofa-buffers/corelib-dart/actions/workflows/ci.yml)
[![coverage](https://sofa-buffers.github.io/corelib-dart/coverage.svg)](https://github.com/sofa-buffers/corelib-dart/actions/workflows/ci.yml)
[![Docs](https://img.shields.io/badge/docs-API%20reference-blue)](https://sofa-buffers.github.io/corelib-dart/)

[GitHub repository](https://github.com/sofa-buffers/corelib-dart)

A **streaming** Dart implementation of the SofaBuffers (*Sofab*) serialization format without
runtime dependencies. Messages of any size are written and read through small buffers, and
the bytes are identical to every other SofaBuffers library.

It is the runtime for **generated code**: [`sofabgen`](https://github.com/sofa-buffers/generator) emits one class per
message that calls the primitives here. The wire format is specified in the [SofaBuffers documentation](https://github.com/sofa-buffers/documentation).

### Requirements

**Dart SDK 3.8** or later.

```console
dart pub add sofa_buffers_corelib
```

### Dependencies

**No runtime dependencies.** For development: `test`, `coverage`, `lints`.

## Why this design

| Goal | How |
|---|---|
| Streaming output | `Encoder` writes into a fixed `Uint8List` and calls a `FlushCallback` when it fills; the buffer can be smaller than the message. |
| Streaming input | `Decoder.feed()` takes chunks of any size; a message may split at any byte. |
| No unnecessary copies | A flush hands out a view of your buffer; a payload is decoded straight into the destination you supply. |
| No allocation on the hot path | Encoder, decoder and destinations can be reused for every message. |
| Small footprint | Fixed-size state, no reflection. |
| Type safety | Typed `write*` methods and a typed `MessageVisitor`. |
| Canonical output in one pass | `beginSequenceLazy` holds a sequence header back until the sequence has content. |
| Cross-language compatibility | The shared conformance vectors run in the test suite. |

## Usage

```dart
import 'package:sofa_buffers_corelib/sofa_buffers_corelib.dart' as sofab;
```

Errors are thrown as `SofabException`; its `SofabError` code is the cause.

### Simple encode

```dart
final bytes = sofab.Encoder.encodeToBytes((e) {
  e.writeUnsigned(1, 0xDEADBEEF);
  e.writeSigned(2, -12345);
  e.writeBool(3, true);
  e.writeString(5, 'sofab');
  e.writeUnsignedArray(6, const [10, 20, 30, 40]);
});
```

### Simple decode

```dart
class MyVisitor extends sofab.MessageVisitor {
  int magic = 0;
  final name = sofab.InlineString(32);         // sized once, to the schema max
  final samples = sofab.InlineInt64Array(64);

  @override
  void onUnsigned(int id, int value) {        // a scalar arrives as its value
    if (id == 1) magic = value;
  }

  @override
  sofab.InlineString? onString(int id, int length) {
    if (id != 5) return null;                 // not ours: skipped, never read
    if (length > 32) invalidate();            // schema maxlen → INVALID
    return name;                              // decoded in place
  }

  @override
  sofab.InlineInt64Array? onUnsignedArray(int id, int count) {
    if (id != 6) return null;
    if (count > 64) invalidate();             // schema count → INVALID
    return samples;
  }
}

final v = MyVisitor();
final status = sofab.Decoder.decode(bytes, v);
assert(status == sofab.DecodeStatus.complete);
print('${v.name} ${v.samples.toList()}');     // 'sofab' [10, 20, 30, 40]
```

| Field | Callback |
|---|---|
| integer, float, bool | receives the value |
| `string`, `blob`, array | receives the length or element count, and returns the destination to decode into, or `null` to skip the field |
| nested message | `onSequenceStart` returns its visitor (`this` is allowed), or `null` to skip it |

Destinations are `InlineString`, `InlineBytes`, `InlineInt64Array`, `InlineFloat32Array` and
`InlineFloat64Array`: storage of a fixed capacity plus a `length`. They are complete when
`decode` or `feed` reports `complete`; there is no second call. A field without a callback is
skipped.

### Sequences: lazy framing

Open a nested message with `beginSequenceLazy`; its header is written together with the first
field inside:

```dart
sofab.Encoder.encodeToBytes((e) {
  e.beginSequenceLazy(1);
  e.endSequence();          // no content → emits NOTHING (not `0E 07`)
});

sofab.Encoder.encodeToBytes((e) {
  e.beginSequenceLazy(1);
  e.writeUnsigned(0, 42);   // content commits the held-back header
  e.endSequence();          // → 0E 00 2A 07, exactly the eager bytes
});

sofab.Encoder.encodeToBytes((e) {
  e.beginSequenceLazy(1);
  e.endSequenceKeep();      // frame forced out → 0E 07
});
```

The closer depends on the position in the schema, not on the value:

| Position | Closer |
|---|---|
| `struct` / `union` field, array field | `endSequence` |
| `struct`, `union` or array **inside** an array | `endSequenceKeep` |
| array field that is empty but has a non-empty default | `endSequenceKeep` |

### Streaming a message larger than the buffer

```dart
final out = BytesBuilder();
final enc = sofab.Encoder(out.add, buffer: Uint8List(8)); // 8-byte buffer!
for (var i = 0; i < 1000; i++) {
  enc.writeUnsigned(i, i); // flushes repeatedly as it fills
}
enc.flush();
```

A sink that returns normally has copied the bytes, and the encoder continues at offset 0 of
the same buffer. A sink may also *take* the buffer. It then calls `installBuffer` before it
returns; the offset given there reserves header room in the next flushed unit:

```dart
late sofab.Encoder enc;
enc = sofab.Encoder(
  (chunk) {
    socket.add(framed(chunk));            // fills the 4 reserved bytes
    enc.installBuffer(Uint8List(1024), offset: 4); // re-arms the reservation
  },
  buffer: Uint8List(1024),
  offset: 4,
);
```

### A caller-supplied buffer with no sink

The buffer holds the whole message, or the write throws `BufferFull`. `written` is a view of
the message:

```dart
final buf = Uint8List(64);                        // sized from the schema
final enc = sofab.Encoder.overBuffer(buf, offset: 4); // 4 bytes framing room
enc.writeString(0, 'fits or throws');
enc.flush();                                      // no sink: a no-op
socket.add(enc.written);                          // exactly the message bytes
```

### OStream (output-stream / writer sink)

A `FlushCallback` is any `void Function(Uint8List)`:

```dart
final file = File('out.sofab').openWrite();
final enc = sofab.Encoder((chunk) => file.add(chunk), buffer: Uint8List(4096));
enc.writeString(0, 'streamed to disk');
enc.flush();
await file.close();
```

### IStream (input-stream / push-feed wrapper)

```dart
final dec = sofab.Decoder(MyVisitor());
await for (final chunk in socket) {
  final status = dec.feed(chunk);
  if (status == sofab.DecodeStatus.invalid) throw 'malformed';
}
// status == complete once the message boundary is reached.
```

| `DecodeStatus` | Meaning |
|---|---|
| `complete` | the bytes end at a field boundary |
| `incomplete` | the bytes end inside a field or an open sequence; feed more, or treat it as truncation at the end of input |
| `invalid` | malformed message |

There is no finish step.

### Generator (generated objects — the common case)

```dart
final ada = Person().set('Ada', 36, ['pioneer', 'mathematician']);

final bytes = ada.encode();                 // one-shot
final back  = Person.decode(bytes);

// streaming out: your buffer, your sink, the same `serialize` the one-shot uses
final enc = sofab.Encoder(sink, buffer: Uint8List(4));
ada.serialize(enc);
enc.flush();

final dec = Person.decoder();               // streaming in
for (final b in bytes) dec.feed([b]);       // one byte at a time
final person = dec.value;                   // assembled incrementally
```

A complete, runnable version is in [`example/person.dart`](example/person.dart).

#### What generated code builds on

| Symbol | Purpose |
|---|---|
| `InlineString`, `InlineBytes`, `InlineInt64Array`, `InlineFloat32Array`, `InlineFloat64Array` | decode destinations; `ensureCapacity` grows one |
| `StringSeq`, `BlobSeq`, `MessageSeq`, `NestedSeq` | collect an array of strings, blobs, structs or arrays |
| `IntMatrixSeq`, `Float32MatrixSeq`, `Float64MatrixSeq` | collect an array of numeric arrays |
| `utf8Length` | the UTF-8 length of a `String`, without encoding it |
| `elementsEqual` | compare two lists element by element; not for floats |
| `floatBitsEqual` | compare two float arrays bit by bit: `-0.0` differs from `0.0`, and a NaN equals only the same NaN |
| `Float32ArrayDefault`, `Float64ArrayDefault` | the default of a float array field, with a fast `matches` |

```dart
// A generated scope: one string destination at id 1, everything else skipped.
class _Scope extends sofab.MessageVisitor {
  final name = sofab.InlineString(16);      // schema maxlen: 16

  @override
  sofab.InlineString? onString(int id, int length) {
    if (id != 1) return null;               // not declared: skipped, never read
    if (length > 16) invalidate();          // schema bound, at the header
    return name;                            // the codec validates the UTF-8
  }
}
```

### Receiver limits

The library has no built-in limits. The length or count reaches your callback before the
payload, so compare it there. `invalidate()` reports a malformed message, `limitExceeded()` a
configured limit:

```dart
@override
sofab.InlineInt64Array? onUnsignedArray(int id, int count) {
  switch (id) {
    case 3:                                    // schema count: 8
      if (count > 8) invalidate();             //   → INVALID
      return readings;                         //   capacity 8, reused
    case 9:                                    // schema-unbounded
      if (count > maxDynArrayCount) limitExceeded();  // → policy
      return samples..ensureCapacity(count);   //   grown by YOU, capped
  }
  return null;                                 // anything else: skipped
}

@override
sofab.InlineBytes? onBlob(int id, int length) {
  if (id != 1) return null;
  if (length > 64) invalidate();               // schema maxlen: 64
  return key;
}
```

The collectors take both limits as arguments: `cap` and `emax` from the schema (`-1` if there
is none), `rcap` and `relemMax` for the configured ones. A configured limit that is needed but
not positive is refused with `SofabError.invalidArgument`:

```dart
sofab.StringSeq(out, /*cap*/ -1, /*emax*/ -1,
    rcap: maxDynArrayCount, relemMax: maxDynStringLen);
```

## Memory handling

| Buffer | Owner | Must stay valid |
|---|---|---|
| Output buffer | caller | until the message is read or flushed |
| View handed to a flush callback | caller | until the callback returns; copy it, or take the buffer |
| Input buffer or chunk | caller | during the `decode` or `feed` call |
| Decode destination | caller | as long as you like; complete once `complete` is reported |

- **Output buffer.** The library never allocates or grows it. A sink only ever receives memory
  inside the installed buffer.
- **`MIN_OUTPUT_BUFFER` is `1`** (`sofab.minOutputBuffer`). It applies to
  `buffer.length - offset` of a buffer installed with a sink; a smaller one is refused with
  `invalidArgument` at the constructor or `installBuffer`. Without a sink there is no minimum.
- **Destinations.** One that is too small is refused with `invalidArgument`, never grown. If
  the decode does not end with `complete`, its content is unspecified.
- **No wire value decides an allocation in the library.** Encoder and decoder allocate in
  their constructors, and there is no library-owned buffer for a field cut by a chunk
  boundary. One 2 KiB block per isolate is shared by all encoders for float arrays.
- **The collectors allocate** on behalf of generated code: they grow the list as its elements
  arrive. That a sparse array does not grow in quadratic time is not tested.
- **NaN** is always written as `0x7FC00000` (`fp32`) or `0x7FF8000000000000` (`fp64`). Its
  sign and payload are lost.

Dart needs a view object for some copies. Each has a fixed size and points into memory you
own:

| View of | When |
|---|---|
| output buffer | once per flush, per `written`, and per installed buffer |
| `String.codeUnits` | once per non-ASCII `writeString` |
| input chunk | at most once per `feed` with integer array elements; once per `decode` that reads an array |
| float destination | once per destination |
| float array to encode | once per array longer than 2 KiB or longer than the room left in the buffer |

## Build & test

```console
dart pub get
dart analyze --fatal-infos
dart test                       # all tests
dart run example/person.dart    # the example
bash bench/run_bench.sh         # release build (AOT) and benchmark
```

The tests include the shared conformance vectors from
[`assets/test_vectors.json`](assets/test_vectors.json); the run prints how many vectors and
checks it executed. The file is copied from `corelib-c-cpp`; a daily job checks that the copy
is current. CI requires more than 90 % line coverage.

## Benchmarks

```console
bash bench/run_bench.sh            # throughput and time per operation, compiled (AOT)
bash bench/run_callgrind.sh        # instructions per operation (needs valgrind)
dart run bench/bench.dart          # throughput only, JIT
dart run bench/perf.dart           # time per operation only, JIT
dart run bench/alloc_profile.dart  # allocations per operation
```

Workloads and output format are the same for every SofaBuffers library ([BENCH_SPEC](https://github.com/sofa-buffers/documentation/blob/main/BENCH_SPEC.md)). The
instruction counts do not depend on the machine's speed; the timings do, and the compiled
ones are the representative ones. The `blob 1MB` rows mostly measure memory bandwidth. Compare them with each other only.

Results for all languages are in the [arena](https://github.com/sofa-buffers/arena).
