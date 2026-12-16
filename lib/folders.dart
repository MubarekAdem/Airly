import 'dart:io';
import 'dart:isolate';
import 'package:archive/archive_io.dart';

Future<File> pack(String path, String cache) async {
  final dir = Directory(path).absolute;
  final name = dir.uri.pathSegments.where((v) => v.isNotEmpty).last;
  final output = await Directory(cache).createTemp('airly-');
  final target = '${output.path}/$name.zip';
  try {
    await Isolate.run(() {
      final zip = ZipFileEncoder()..create(target);
      try {
        for (final e in dir.listSync(recursive: true, followLinks: false)) {
          if (e.path.startsWith(output.path)) continue;
          final relative = e.path
              .substring(dir.path.length)
              .split(Platform.pathSeparator)
              .where((v) => v.isNotEmpty)
              .join('/');
          if (relative.split('/').any((v) => v.startsWith('.'))) continue;
          if (e is File) zip.addFileSync(e, '$name/$relative');
          if (e is Directory)
            zip.addArchiveFile(ArchiveFile.directory('$name/$relative/'));
        }
      } finally {
        zip.closeSync();
      }
    });
    return File(target);
  } catch (_) {
    await output.delete(recursive: true);
    rethrow;
  }
}
