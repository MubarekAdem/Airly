import '../lib/security.dart';
import '../lib/folders.dart';
import 'package:archive/archive.dart';
import 'dart:io';

import '../lib/transfer.dart';

Future<void> main() async {
  final d = await Directory.systemTemp.createTemp();
  final s = Airly(d, () {});
  late HttpClient c;
  try {
    await s.start('127.0.0.1');
    c = pinned(s.fingerprint);
    final base = s.link!;
    Future<HttpClientResponse> pair(String code) async {
      final req = await c.postUrl(Uri.parse('${base}pair'));
      req.contentLength = 6;
      req.write(code);
      return req.close();
    }

    if ((await pair('abcdef')).statusCode != 403) throw StateError('PIN');
    final waiting = pair(s.pin);
    while (s.pending.isEmpty) {
      await Future.delayed(const Duration(milliseconds: 10));
    }
    s.pending.values.single.complete(true);
    final result = await waiting;
    final token = String.fromCharCodes(await result.expand((e) => e).toList());
    final url = '$base$token/';

    s.files['abc'] = await File('${d.path}/a').writeAsString('hello');
    Future<String> check(String path, int status, {bool put = false}) async {
      final req = await c.openUrl(put ? 'PUT' : 'GET', Uri.parse(url + path));
      if (put) req.write('test');
      final res = await req.close();
      if (res.statusCode != status) throw StateError('$path ${res.statusCode}');
      return String.fromCharCodes(await res.expand((e) => e).toList());
    }

    if (!(await check('', 200)).contains('Start auto-receive'))
      throw StateError('web page');
    await check('abc?preview=1', 404);
    s.files['photo'] = await File(
      '${d.path}/image.jpg',
    ).writeAsString('preview');
    if (await check('photo?preview=1', 200) != 'preview' || s.events.isNotEmpty)
      throw StateError('preview');
    if (!(await check('list', 200)).contains('image.jpg'))
      throw StateError('live addition');
    s.files.remove('photo');
    if ((await check('list', 200)).contains('image.jpg'))
      throw StateError('live removal');
    await check('../bad/list', 404);
    await check('list', 200);
    if (await check('abc', 200) != 'hello') throw StateError('download');
    await check('upload?name=a', 403, put: true);
    s.uploads = true;
    await check('upload?name=..%2Fa', 400, put: true);
    final saved = await check('upload?name=a', 200, put: true);
    if (saved == 'a' || await File('${d.path}/$saved').readAsString() != 'test')
      throw StateError('upload');
    if (s.active.isNotEmpty) throw StateError('stale progress');
    final stream = s.monitor(Stream.value([1, 2, 3]), 'sample', 6);
    await for (final chunk in stream) {
      if (s.active.values.single.ratio != 0.5 || chunk.length != 3)
        throw StateError('progress');
    }
    if (s.active.isNotEmpty) throw StateError('cleanup');
    s.guests.clear();
    await check('list', 404);
    final control = FlowControl()..toggle();
    var advanced = false;
    final waitingForResume = control.check().then((_) {
      advanced = true;
    });
    await Future.delayed(const Duration(milliseconds: 40));
    if (advanced) throw StateError('pause');
    control.toggle();
    await waitingForResume;
    control.toggle();
    control.cancel();
    try {
      await control.check();
      throw StateError('cancel');
    } on HttpException {}
    final folder = await Directory('${d.path}/Folder').create();
    await Directory('${folder.path}/nested').create();
    await File('${folder.path}/nested/example.txt').writeAsString('hello');
    await File('${folder.path}/.hidden').writeAsString('hidden');
    await Link('${folder.path}/link').create('${d.path}/a');
    final zip = await pack(folder.path, d.path);
    final contents = ZipDecoder().decodeBytes(await zip.readAsBytes());
    if (contents.findFile('Folder/nested/example.txt') == null ||
        contents.length != 2)
      throw StateError('zip');
    print('Passed');
  } finally {
    await s.stop();
    c.close(force: true);
    await d.delete(recursive: true);
  }
}
