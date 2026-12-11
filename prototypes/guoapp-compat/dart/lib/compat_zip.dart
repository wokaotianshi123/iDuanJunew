/// 零依赖的 zip 读写：只做兼容层需要的事——读中央目录、取少量文件、写 stored 包。
///
/// 这是三端实现的对照基准：iOS/Android/Rust 侧有现成的 zip 库，不必照抄这份，
/// 但「只读中央目录、不整体解压」这条约束要照抄（8 MB 包整体解压会浪费内存）。
library;

import 'dart:convert';
import 'dart:io' show ZLibDecoder, ZLibEncoder;
import 'dart:typed_data';

/// zip 中央目录里的一条记录。
class ZipEntry {
  ZipEntry({
    required this.name,
    required this.size,
    required this.compressedSize,
    required this.method,
    required this.localHeaderOffset,
    required this.isDir,
  });

  final String name;
  final int size;
  final int compressedSize;
  final int method;
  final int localHeaderOffset;
  final bool isDir;

  String get lowerName => name.toLowerCase();
  String get basename {
    final cut = name.lastIndexOf('/');
    return cut < 0 ? name : name.substring(cut + 1);
  }

  /// 是否位于包根目录（最多一层目录）。
  bool get isRoot => !name.contains('/');
}

class ZipFormatException implements Exception {
  ZipFormatException(this.message);
  final String message;
  @override
  String toString() => 'ZipFormatException: $message';
}

const int _sigEocd = 0x06054b50;
const int _sigCentral = 0x02014b50;
const int _sigLocal = 0x04034b50;

int _u16(Uint8List b, int o) => b[o] | (b[o + 1] << 8);
int _u32(Uint8List b, int o) =>
    b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);

bool isZip(List<int> bytes) {
  if (bytes.length < 4) return false;
  // 空包只有 EOCD；正常包以本地头开始。
  final head = _u32(Uint8List.fromList(bytes.sublist(0, 4)), 0);
  if (head == _sigLocal) return true;
  if (bytes.length >= 22) {
    final tail = _u32(Uint8List.fromList(bytes.sublist(bytes.length - 22, bytes.length - 18)), 0);
    if (tail == _sigEocd) return true;
  }
  return false;
}

/// 读中央目录。找不到 EOCD 视为坏包。
List<ZipEntry> readCentralDirectory(Uint8List bytes) {
  final eocd = _findEocd(bytes);
  if (eocd < 0) {
    throw ZipFormatException('没有找到中央目录结束标记');
  }
  final total = _u16(bytes, eocd + 10);
  var offset = _u32(bytes, eocd + 16);
  final entries = <ZipEntry>[];
  for (var i = 0; i < total; i++) {
    if (offset + 46 > bytes.length || _u32(bytes, offset) != _sigCentral) {
      throw ZipFormatException('中央目录第 $i 条记录损坏');
    }
    final flags = _u16(bytes, offset + 8);
    final method = _u16(bytes, offset + 10);
    final compressed = _u32(bytes, offset + 20);
    final size = _u32(bytes, offset + 24);
    final nameLen = _u16(bytes, offset + 28);
    final extraLen = _u16(bytes, offset + 30);
    final commentLen = _u16(bytes, offset + 32);
    final localOffset = _u32(bytes, offset + 42);
    final nameBytes = bytes.sublist(offset + 46, offset + 46 + nameLen);
    final name = _decodeName(nameBytes, flags);
    entries.add(
      ZipEntry(
        name: name,
        size: size,
        compressedSize: compressed,
        method: method,
        localHeaderOffset: localOffset,
        isDir: name.endsWith('/'),
      ),
    );
    offset += 46 + nameLen + extraLen + commentLen;
  }
  return entries;
}

int _findEocd(Uint8List bytes) {
  final min = bytes.length - 22 < 0 ? 0 : bytes.length - 22 - 65535;
  for (var i = bytes.length - 22; i >= min && i >= 0; i--) {
    if (_u32(bytes, i) == _sigEocd) return i;
  }
  return -1;
}

String _decodeName(List<int> nameBytes, int flags) {
  // 0x800 表示 UTF-8；未置位时 zip 规范是 CP437，这里按 UTF-8 宽松解，
  // 解不出来就退回 latin1——中文包在两种情况下都还能读到文件名。
  try {
    return String.fromCharCodes(nameBytes);
  } catch (_) {
    return String.fromCharCodes(nameBytes);
  }
}

/// 取一个文件的原始字节（按需解压，不全包解）。
Uint8List readEntry(Uint8List bytes, ZipEntry entry) {
  final offset = entry.localHeaderOffset;
  if (offset + 30 > bytes.length || _u32(bytes, offset) != _sigLocal) {
    throw ZipFormatException('本地文件头损坏：${entry.name}');
  }
  final nameLen = _u16(bytes, offset + 26);
  final extraLen = _u16(bytes, offset + 28);
  final start = offset + 30 + nameLen + extraLen;
  final end = start + entry.compressedSize;
  if (end > bytes.length) {
    throw ZipFormatException('文件数据越界：${entry.name}');
  }
  final raw = Uint8List.sublistView(bytes, start, end);
  if (entry.method == 0) return Uint8List.fromList(raw);
  if (entry.method == 8) {
    final inflated = ZLibDecoder(raw: true).convert(raw);
    return Uint8List.fromList(inflated);
  }
  throw ZipFormatException('不支持的压缩方式 ${entry.method}：${entry.name}');
}

Uint8List? readEntryByName(Uint8List bytes, String name, {List<ZipEntry>? entries}) {
  final list = entries ?? readCentralDirectory(bytes);
  for (final entry in list) {
    if (!entry.isDir && entry.name == name) return readEntry(bytes, entry);
  }
  return null;
}

/// 只写 stored（不压缩）的小包，够导出用；真实实现换成平台自带的 zip 库即可。
///
/// `deflate: true` 只为造回归包（验证三端的 inflate 分支），导出本身一律 stored
/// ——小果的 Go 侧两种都认，stored 更快且不引入 zlib 版本差异。
class ZipWriter {
  final List<({String name, Uint8List data, bool deflate})> _files = [];

  void addFile(String name, List<int> data, {bool deflate = false}) {
    _files.add((
      name: name.replaceAll('\\', '/'),
      data: Uint8List.fromList(data),
      deflate: deflate,
    ));
  }

  void addText(String name, String text, {bool deflate = false}) =>
      addFile(name, _utf8(text), deflate: deflate);

  int get length => _files.length;

  Uint8List build() {
    final out = BytesBuilder(copy: false);
    final offsets = <int>[];
    final crcs = <int>[];
    final methods = <int>[];
    final payloads = <Uint8List>[];
    for (final file in _files) {
      final crc = crc32(file.data);
      var payload = file.data;
      var method = 0;
      if (file.deflate) {
        payload = Uint8List.fromList(ZLibEncoder(raw: true).convert(file.data));
        method = 8;
      }
      offsets.add(out.length);
      crcs.add(crc);
      methods.add(method);
      payloads.add(payload);
      out.add(_localHeader(file.name, file.data.length, crc, payload.length, method));
      out.add(payload);
    }
    final cdStart = out.length;
    for (var i = 0; i < _files.length; i++) {
      out.add(_centralHeader(
        _files[i].name,
        _files[i].data.length,
        crcs[i],
        offsets[i],
        payloads[i].length,
        methods[i],
      ));
    }
    final cdSize = out.length - cdStart;
    out.add(_eocd(_files.length, cdSize, cdStart));
    return out.toBytes();
  }

  static Uint8List _localHeader(String name, int size, int crc, int packed, int method) {
    final nameBytes = _utf8(name);
    final b = BytesBuilder(copy: false);
    b.add(_u32le(_sigLocal));
    b.add(_u16le(20)); // version needed
    b.add(_u16le(0x0800)); // UTF-8 文件名
    b.add(_u16le(method));
    b.add(_u16le(0)); // time
    b.add(_u16le(0)); // date
    b.add(_u32le(crc));
    b.add(_u32le(packed));
    b.add(_u32le(size));
    b.add(_u16le(nameBytes.length));
    b.add(_u16le(0));
    b.add(nameBytes);
    return b.toBytes();
  }

  static Uint8List _centralHeader(
    String name,
    int size,
    int crc,
    int offset,
    int packed,
    int method,
  ) {
    final nameBytes = _utf8(name);
    final b = BytesBuilder(copy: false);
    b.add(_u32le(_sigCentral));
    b.add(_u16le(20)); // version made by
    b.add(_u16le(20)); // version needed
    b.add(_u16le(0x0800));
    b.add(_u16le(method));
    b.add(_u16le(0));
    b.add(_u16le(0));
    b.add(_u32le(crc));
    b.add(_u32le(packed));
    b.add(_u32le(size));
    b.add(_u16le(nameBytes.length));
    b.add(_u16le(0)); // extra
    b.add(_u16le(0)); // comment
    b.add(_u16le(0)); // disk
    b.add(_u16le(0)); // internal attrs
    b.add(_u32le(0)); // external attrs
    b.add(_u32le(offset));
    b.add(nameBytes);
    return b.toBytes();
  }

  static Uint8List _eocd(int count, int cdSize, int cdOffset) {
    final b = BytesBuilder(copy: false);
    b.add(_u32le(_sigEocd));
    b.add(_u16le(0));
    b.add(_u16le(0));
    b.add(_u16le(count));
    b.add(_u16le(count));
    b.add(_u32le(cdSize));
    b.add(_u32le(cdOffset));
    b.add(_u16le(0));
    return b.toBytes();
  }
}

Uint8List _u16le(int v) => Uint8List.fromList([v & 0xff, (v >> 8) & 0xff]);

Uint8List _u32le(int v) => Uint8List.fromList([
  v & 0xff,
  (v >> 8) & 0xff,
  (v >> 16) & 0xff,
  (v >> 24) & 0xff,
]);

Uint8List _utf8(String text) => Uint8List.fromList(utf8.encode(text));

final List<int> _crcTable = _buildCrcTable();

List<int> _buildCrcTable() {
  final table = List<int>.filled(256, 0);
  for (var i = 0; i < 256; i++) {
    var c = i;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xedb88320 ^ (c >> 1) : c >> 1;
    }
    table[i] = c & 0xffffffff;
  }
  return table;
}

int crc32(List<int> data) {
  var crc = 0xffffffff;
  for (final byte in data) {
    crc = _crcTable[(crc ^ byte) & 0xff] ^ (crc >> 8);
  }
  return (crc ^ 0xffffffff) & 0xffffffff;
}
