import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

void main() {
  const abis = {
    'arm64-v8a': 64,
    'armeabi-v7a': 32,
    'x86': 32,
    'x86_64': 64,
  };

  test('there are binaries for all ABIs', () {
    final directories = Directory('native/jni').listSync();
    expect(directories.map((e) => e.uri.pathSegments.lastWhere((s) => s != '')),
        unorderedEquals(abis.keys));
  });

  abis.forEach((abi, bits) {
    group(abi, () {
      late _Elf elf;

      setUp(() => elf = _Elf(File('native/jni/$abi/libzmq.so')));

      test('has the correct word size', () => expect(elf.bits, bits));

      test('only needs libraries provided by Android', () {
        expect(elf.neededLibraries, isNotEmpty);
        expect(
            elf.neededLibraries,
            everyElement(
                isIn(['libc.so', 'libm.so', 'libdl.so', 'liblog.so'])));
      });

      test('supports 16 KB pages', () {
        expect(elf.loadAlignments, isNotEmpty);
        expect(elf.loadAlignments, everyElement(greaterThanOrEqualTo(0x4000)));
      }, skip: bits == 32 ? 'Only required for 64 bit' : null);
    });
  });
}

/// Minimal parser for little endian ELF files
class _Elf {
  final ByteData _data;

  _Elf(File file) : _data = ByteData.sublistView(file.readAsBytesSync());

  int get bits => _data.getUint8(4) == 2 ? 64 : 32;

  int _uint(int offset) => bits == 64
      ? _data.getUint64(offset, Endian.little)
      : _data.getUint32(offset, Endian.little);

  /// Offsets of all program headers of the given [type]
  Iterable<int> _programHeaders(int type) sync* {
    final start = _uint(bits == 64 ? 32 : 28);
    final size = _data.getUint16(bits == 64 ? 54 : 42, Endian.little);
    final count = _data.getUint16(bits == 64 ? 56 : 44, Endian.little);
    for (var i = 0; i < count; ++i) {
      final offset = start + i * size;
      if (_data.getUint32(offset, Endian.little) == type) {
        yield offset;
      }
    }
  }

  /// Alignments of all PT_LOAD segments
  List<int> get loadAlignments => _programHeaders(1)
      .map((header) => _uint(header + (bits == 64 ? 48 : 28)))
      .toList();

  int _toFileOffset(int address) {
    for (final header in _programHeaders(1)) {
      final offset = _uint(header + (bits == 64 ? 8 : 4));
      final start = _uint(header + (bits == 64 ? 16 : 8));
      final size = _uint(header + (bits == 64 ? 32 : 16));
      if (address >= start && address < start + size) {
        return address - start + offset;
      }
    }
    throw StateError('Address is not part of the file');
  }

  /// Names of all DT_NEEDED libraries
  List<String> get neededLibraries {
    final word = bits ~/ 8;
    var offset = _uint(_programHeaders(2).single + (bits == 64 ? 8 : 4));
    final names = <int>[];
    late int strings;
    for (; _uint(offset) != 0; offset += 2 * word) {
      final value = _uint(offset + word);
      if (_uint(offset) == 1) names.add(value);
      if (_uint(offset) == 5) strings = _toFileOffset(value);
    }
    return names.map((name) {
      var end = strings + name;
      while (_data.getUint8(end) != 0) {
        ++end;
      }
      return ascii.decode(Uint8List.sublistView(_data, strings + name, end));
    }).toList();
  }
}
