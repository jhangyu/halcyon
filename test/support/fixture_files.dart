import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Writes [bytes] to `<dir>/<name>` and closes the write handle before the
/// returned future completes.
///
/// The tests that use this rename or copy the fixture microseconds later. On
/// Windows `File.writeAsBytes` closes its streaming sink lazily, so a rename
/// right after it can throw errno 32 ("used by another process"). Writing
/// through a [RandomAccessFile] with an explicit `flush()` + `close()`
/// releases our own handle deterministically, so that self-inflicted cause is
/// removed. No wait or retry follows: a handle some other process takes is
/// not this test's to wait out, and the production rename/copy is never
/// wrapped, so a genuine rename defect still surfaces as a test failure.
Future<File> writeFixtureBytes(
  Directory dir,
  String name,
  List<int> bytes,
) async {
  final file = File(p.join(dir.path, name));
  final raf = await file.open(mode: FileMode.write);
  try {
    await raf.writeFrom(bytes);
    await raf.flush();
  } finally {
    await raf.close();
  }
  return file;
}

/// String convenience wrapper around [writeFixtureBytes]; mirrors the behaviour
/// of `File.writeAsString` (UTF-8) for fixtures that later get renamed/copied.
Future<File> writeFixtureString(
  Directory dir,
  String name,
  String contents,
) =>
    writeFixtureBytes(dir, name, utf8.encode(contents));
