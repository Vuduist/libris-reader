import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:libris/models/reader_models.dart';
import 'package:libris/services/tts_queue.dart';

import 'libris.dart';

/// Голоса Piper: имя → путь в huggingface.co/rhasspy/piper-voices.
const voices = {
  'dmitri': 'ru/ru_RU/dmitri/medium/ru_RU-dmitri-medium',
  'irina': 'ru/ru_RU/irina/medium/ru_RU-irina-medium',
  'ruslan': 'ru/ru_RU/ruslan/medium/ru_RU-ruslan-medium',
  'denis': 'ru/ru_RU/denis/medium/ru_RU-denis-medium',
  'natasha': 'ru/ru_RU/natasha/medium/ru_RU-natasha-medium',
  'ryan': 'en/en_US/ryan/medium/en_US-ryan-medium',
};
const englishVoice = 'ryan';

/// Состояние озвучки: его читает виджет.
File get playerFile => File('$stateDir/player.json');
String get _socket => '$stateDir/speech.sock';

/// Передаёт команду играющей озвучке; если её нет, play и resume запускают.
Future<void> sendSpeech(List<String> args) async {
  final playing = await _connect();
  if (args case ['play', _, _, _, _, _]) {
    if (playing != null) await _tell(playing, ['stop']);
    // отдельный сеанс: чтение не прервётся, когда закроется экран виджета
    await Process.start(
        '/usr/bin/setsid',
        [Platform.resolvedExecutable, 'speaker', ...args.skip(1)],
        mode: ProcessStartMode.detached);
    return;
  }
  if (playing != null) return _tell(playing, args);
  final last = playerFile.existsSync()
      ? jsonDecode(playerFile.readAsStringSync()) as Map
      : const {};
  if (args case ['resume'] when last['id'] != null) {
    return sendSpeech([
      'play',
      for (final key in ['id', 'chapter', 'block', 'voice', 'rate'])
        '${last[key]}'
    ]);
  }
  // процесс убили вместе с лаунчером: файл не должен говорить «играет»
  if (last.isNotEmpty) {
    playerFile.writeAsStringSync(jsonEncode({...last, 'status': 'off'}));
  }
}

Future<Socket?> _connect() async {
  try {
    return await Socket.connect(
        InternetAddress(_socket, type: InternetAddressType.unix), 0);
  } on SocketException {
    return null;
  }
}

/// Ждёт, пока озвучка примет команду и закроет соединение.
Future<void> _tell(Socket socket, List<String> args) async {
  socket.writeln(jsonEncode(args));
  await socket.flush();
  await socket.drain<void>().timeout(const Duration(seconds: 5),
      onTimeout: () {});
  socket.destroy();
}

class Speaker {
  final WidgetLibrary library;
  final String id;
  int chapter;
  int block;
  String voice;
  double rate;

  Speaker(this.library, this.id, this.chapter, this.block, String voice,
      this.rate)
      : voice = voices.containsKey(voice) ? voice : voices.keys.first;

  late final ReaderBook _book;
  late final Directory _temp;
  late final ServerSocket _server;
  List<TtsItem> _queue = const [];
  int _index = 0;

  Piper? _piper;
  String _piperKey = '';
  Process? _sound;
  final _ready = <int, Future<String>>{}; // номер в очереди → wav

  String _status = 'preparing';
  String? _error;
  double? _progress;
  int _sleepAt = 0;
  Timer? _sleep;
  Timer? _idle;
  int _savedAt = 0;

  /// Растёт при каждой команде: начатый кусок понимает, что устарел.
  int _generation = 0;
  var _wake = Completer<void>();
  bool _stopped = false;

  Future<void> run() async {
    final old = File(_socket);
    if (old.existsSync()) old.deleteSync();
    _server = await ServerSocket.bind(
        InternetAddress(_socket, type: InternetAddressType.unix), 0);
    _server.listen(_serve);
    ProcessSignal.sigterm.watch().listen((_) => _stop());
    _temp = Directory.systemTemp.createTempSync('libris-speech');
    _write();
    try {
      _book = await library.text(id);
      _openChapter(chapter, block);
      while (!_stopped) {
        if (_status == 'paused') {
          await _wake.future;
          continue;
        }
        await _step();
      }
    } catch (e) {
      _error = e is StateError ? e.message : '$e';
    } finally {
      _stopped = true;
      _status = 'off';
      _write();
      _piper?.close();
      _sound?.kill();
      await library.position(id, chapter, block);
      await _server.close();
      if (old.existsSync()) old.deleteSync();
      _temp.deleteSync(recursive: true);
    }
  }

  void _openChapter(int n, int fromBlock) {
    chapter = n.clamp(0, _book.chapters.length - 1);
    // короткие куски: первый звук не ждёт синтеза целого абзаца
    _queue = buildTtsQueue(_book.chapters[chapter], maxLength: 250);
    final at = _queue.indexWhere((q) => q.blockIndex >= fromBlock);
    _index = at < 0 ? _queue.length : at;
    _drop();
  }

  void _drop() {
    _ready.clear();
    _generation++;
    _sound?.kill();
    if (!_wake.isCompleted) _wake.complete();
    _wake = Completer<void>();
  }

  Future<void> _step() async {
    if (_index >= _queue.length) {
      if (chapter + 1 >= _book.chapters.length) {
        _stopped = true;
        return;
      }
      _openChapter(chapter + 1, 0);
      block = 0;
      _savedAt = 0; // виджет откроет новую главу по сохранённому месту
      return;
    }
    final generation = _generation;
    final index = _index;
    await _prepareVoice();
    if (generation != _generation) return;
    // синтез идёт на два куска впереди звука, поэтому пауз между ними нет
    for (var i = index; i < index + 3 && i < _queue.length; i++) {
      _ready[i] ??= _piper!.say(_queue[i].text, '${_temp.path}/$generation-$i.wav')
        ..ignore();
    }
    block = _queue[index].blockIndex;
    final wav = await _ready.remove(index)!;
    if (generation != _generation) return;
    if (_status != 'playing' || block != _shownBlock) {
      if (now() - _savedAt > 10000) {
        _savedAt = now();
        await library.position(id, chapter, block);
        if (generation != _generation) return;
      }
      _status = 'playing';
      _write();
    }
    final sound = _sound = await Process.start('paplay', [wav]);
    sound.stdout.drain<void>().ignore();
    final failure = sound.stderr.transform(utf8.decoder).join();
    if (generation != _generation) sound.kill();
    final code = await sound.exitCode;
    File(wav).deleteSync();
    if (generation != _generation) return;
    if (code != 0) throw StateError('Звук не воспроизводится: ${await failure}');
    _index = index + 1;
  }

  /// Голос и Piper: скачиваются при первом включении.
  Future<void> _prepareVoice() async {
    final english = (detectLanguage([_book.chapters[chapter]], 3000,
                minLetters: 200) ??
            detectLanguage(_book.chapters, 20000)) ==
        'en-US';
    final name = english ? englishVoice : voice;
    final key = '$name $rate';
    if (_piper != null && key == _piperKey) return;
    _piper?.close();
    _piper = null;
    await install(name, (p) {
      if (_status != 'downloading' || ((_progress ?? 0) - p).abs() > 0.01) {
        _status = 'downloading';
        _progress = p;
        _write();
      }
    });
    _progress = null;
    _piper = await Piper.start(name, rate);
    _piperKey = key;
  }

  Future<void> _serve(Socket socket) async {
    try {
      final line = await socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first;
      await _command((jsonDecode(line) as List).cast<String>());
    } catch (_) {
      // непонятная команда озвучку не прерывает
    } finally {
      socket.destroy();
    }
  }

  Future<void> _command(List<String> args) async {
    switch (args) {
      case ['pause'] when _status != 'paused':
        _status = 'paused';
        _drop();
        // модель голоса занимает память: долгая пауза завершает процесс,
        // а «продолжить» запустит его с того же места
        _idle = Timer(const Duration(minutes: 5), _stop);
        await library.position(id, chapter, block);
      case ['resume'] when _status == 'paused':
        _idle?.cancel();
        _status = 'preparing';
        _drop();
      case ['stop']:
        _stop();
      case ['next'] || ['prev']:
        final step = args.first == 'next' ? 1 : -1;
        var i = _index;
        while (i >= 0 && i < _queue.length && _queue[i].blockIndex == block) {
          i += step;
        }
        // назад — к началу предыдущего абзаца, а не к его последнему куску
        if (i >= 0 && i < _queue.length) {
          final target = _queue[i].blockIndex;
          i = _queue.indexWhere((q) => q.blockIndex == target);
          block = target;
        }
        _index = i.clamp(0, _queue.length);
        _drop();
      case ['rate', final value]:
        rate = double.parse(value).clamp(0.5, 2.5);
        _drop();
      case ['voice', final name] when voices.containsKey(name):
        voice = name;
        _drop();
      case ['sleep', final value]:
        final minutes = int.parse(value);
        _sleep?.cancel();
        _sleepAt = minutes == 0 ? 0 : now() ~/ 1000 + minutes * 60;
        if (minutes > 0) _sleep = Timer(Duration(minutes: minutes), _stop);
    }
    _write();
  }

  void _stop() {
    _stopped = true;
    _drop();
  }

  int _shownBlock = -1;

  void _write() {
    _shownBlock = block;
    final part = File('${playerFile.path}.part')
      ..writeAsStringSync(jsonEncode({
        'status': _status,
        'id': id,
        'chapter': chapter,
        'block': block,
        'voice': voice,
        'rate': rate,
        'progress': _progress,
        'sleepAt': _sleepAt,
        'error': _error,
      }));
    part.renameSync(playerFile.path);
  }
}

/// Процесс Piper: держит голос в памяти и пишет по wav на кусок текста.
class Piper {
  final Process _process;
  final _waiting = <Completer<void>>[];

  Piper._(this._process) {
    _process.stderr.drain<void>().ignore();
    _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((_) => _waiting.removeAt(0).complete(), onDone: () {
      for (final w in _waiting) {
        w.completeError(StateError('Синтез речи остановился'));
      }
      _waiting.clear();
    });
    _process.stdin.done.ignore();
  }

  static Future<Piper> start(String voice, double rate) async =>
      Piper._(await Process.start('$dataDir/piper/piper', [
        '-q',
        '--json-input',
        '-m',
        '$dataDir/voices/$voice.onnx',
        '-c',
        '$dataDir/voices/$voice.json',
        '--length_scale',
        (1 / rate).toStringAsFixed(3),
      ]));

  Future<String> say(String text, String wav) async {
    final done = Completer<void>();
    _waiting.add(done);
    _process.stdin.writeln(jsonEncode({'text': text, 'output_file': wav}));
    await done.future;
    return wav;
  }

  void close() => _process.kill();
}

const _piperUrl = 'https://github.com/rhasspy/piper/releases/download/'
    '2023.11.14-2/piper_linux_aarch64.tar.gz';
const _piperSha =
    'fea0fd2d87c54dbc7078d0f878289f404bd4d6eea6e7444a77835d1537ab88eb';

Future<void> install(String voice, void Function(double) onProgress) async {
  Directory('$dataDir/voices').createSync(recursive: true);
  if (!File('$dataDir/piper/piper').existsSync()) {
    final archive = '$dataDir/piper.tar.gz';
    await _download(_piperUrl, archive, onProgress);
    final sum = await Process.run('sha256sum', [archive]);
    if (!'${sum.stdout}'.startsWith(_piperSha)) {
      File(archive).deleteSync();
      throw StateError('Piper скачался с ошибкой, попробуйте ещё раз');
    }
    final temp = Directory('$dataDir/piper.part')..createSync();
    final tar = await Process.run('tar', ['xzf', archive, '-C', temp.path]);
    if (tar.exitCode != 0) throw StateError('Piper не распаковался');
    Directory('${temp.path}/piper').renameSync('$dataDir/piper');
    temp.deleteSync(recursive: true);
    File(archive).deleteSync();
  }
  final model = File('$dataDir/voices/$voice.onnx');
  if (model.existsSync()) return;
  final url =
      'https://huggingface.co/rhasspy/piper-voices/resolve/main/${voices[voice]}.onnx';
  final raw = '$dataDir/voices/$voice.raw.json';
  await _download('$url.json', raw, (_) {});
  final config = jsonDecode(File(raw).readAsStringSync()) as Map;
  // эта версия Piper не запускается, если фонема длиннее одного символа;
  // сама она таких не выдаёт, так что они лишние
  (config['phoneme_id_map'] as Map).removeWhere((k, _) => '$k'.runes.length != 1);
  File('$dataDir/voices/$voice.json').writeAsStringSync(jsonEncode(config));
  File(raw).deleteSync();
  await _download(url, model.path, onProgress);
}

/// Качает с докачкой: голос весит 60 МБ, а связь может оборваться.
Future<void> _download(
    String url, String path, void Function(double) onProgress) async {
  final part = File('$path.part');
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    for (var attempt = 1;; attempt++) {
      try {
        var have = part.existsSync() ? part.lengthSync() : 0;
        final request = await client.getUrl(Uri.parse(url));
        if (have > 0) request.headers.set('range', 'bytes=$have-');
        final response = await request.close();
        if (response.statusCode == 416) {
          part.deleteSync();
          throw const HttpException('range');
        }
        if (response.statusCode != 200 && response.statusCode != 206) {
          throw HttpException('HTTP ${response.statusCode}');
        }
        if (response.statusCode == 200) have = 0;
        final total = have + response.contentLength;
        final sink =
            part.openWrite(mode: have > 0 ? FileMode.append : FileMode.write);
        try {
          await for (final chunk
              in response.timeout(const Duration(seconds: 30))) {
            sink.add(chunk);
            have += chunk.length;
            if (response.contentLength > 0) onProgress(have / total);
          }
        } finally {
          await sink.close();
        }
        if (response.contentLength > 0 && have != total) {
          throw const HttpException('обрыв');
        }
        part.renameSync(path);
        return;
      } catch (e) {
        if (attempt >= 5) {
          throw StateError('Голос не скачался, проверьте интернет');
        }
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    }
  } finally {
    client.close(force: true);
  }
}
