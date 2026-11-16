import 'dart:typed_data';

/// Packs BLE Opus packets into the ARM realtime upload body format:
/// concatenation of `uint16 little-endian length + raw opus packet`.
///
/// Each [frame] is one Opus packet exactly as received over BLE (no TOC
/// rewriting). Length is the packet byte count and must fit in 16 bits.
class OpusFramesPacker {
  const OpusFramesPacker._();

  /// Packs [frames] into a single contiguous buffer.
  static Uint8List pack(List<Uint8List> frames) {
    var total = 0;
    for (final frame in frames) {
      if (frame.length > 0xffff) {
        throw ArgumentError('Opus frame length ${frame.length} exceeds uint16');
      }
      total += 2 + frame.length;
    }
    final out = Uint8List(total);
    final bd = ByteData.sublistView(out);
    var offset = 0;
    for (final frame in frames) {
      bd.setUint16(offset, frame.length, Endian.little);
      offset += 2;
      out.setRange(offset, offset + frame.length, frame);
      offset += frame.length;
    }
    return out;
  }

  /// Inverse of [pack].
  static List<Uint8List> unpack(Uint8List body) {
    final frames = <Uint8List>[];
    final bd = ByteData.sublistView(body);
    var offset = 0;
    while (offset + 2 <= body.length) {
      final len = bd.getUint16(offset, Endian.little);
      offset += 2;
      if (offset + len > body.length) {
        throw FormatException('truncated opus frame at offset ${offset - 2}');
      }
      frames.add(Uint8List.fromList(body.sublist(offset, offset + len)));
      offset += len;
    }
    if (offset != body.length) {
      throw FormatException('trailing ${body.length - offset} bytes after last frame');
    }
    return frames;
  }
}
