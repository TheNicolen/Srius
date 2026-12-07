import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'basys3_project.dart';
import 'xsim_session.dart';
import 'sirius_c.dart';

class SiriusSession implements BoardSimulationSession {
  static const version = '0.2.0';

  SiriusSession({
    required this.msysRoot,
    required this.yosysRoot,
    required this.project,
    required this.sessionRoot,
    this.onStatus,
  });

  final String msysRoot;
  final String yosysRoot;
  final Basys3Project project;
  final Directory sessionRoot;
  final void Function(String)? onStatus;

  @override
  Directory? directory;
  @override
  String log = '';
  Process? _process;
  StreamIterator<String>? _replies;
  bool _closed = false;
  bool _busy = false;
  bool captureVga = false;
  ({int bit, int hz, int duty})? generator;

  static Future<bool> availableMsys2(String root) =>
      File('$root/ucrt64/bin/gcc.exe').exists();

  static Future<String?> discoverMsys2() async {
    for (final root in [
      Platform.environment['ARCLAB_MSYS2_ROOT'],
      'C:/msys64',
      'D:/msys64',
      if (Platform.environment['USERPROFILE'] case final home?)
        '$home/Documents/Codex/msys64',
    ]) {
      if (root != null && root.isNotEmpty && await availableMsys2(root)) {
        return root;
      }
    }
    return null;
  }

  static Future<String?> discoverYosys() async {
    for (final root in [
      Platform.environment['ARCLAB_OSS_CAD_ROOT'],
      'C:/oss-cad-suite',
    ]) {
      if (root != null &&
          await File('$root/bin/yosys.exe').exists() &&
          await File('$root/share/yosys/plugins/slang.so').exists()) {
        return root;
      }
    }
    return null;
  }

  @override
  Future<XsimState> start() async {
    if (_closed || directory != null) throw StateError('Sesión ya utilizada.');
    if (!await availableMsys2(msysRoot)) {
      throw StateError('Sirius requiere una raíz MSYS2 con GCC UCRT64.');
    }
    final root = await sessionRoot.create(recursive: true);
    final work = directory = await root.createTemp('arclab_sirius_');
    final sources = <String>[];
    final includes = <String>[];
    for (final (i, file) in project.files.indexed) {
      final ext = file.path.split('.').last.toLowerCase();
      final folder = 'rtl/$i';
      await Directory('${work.path}/$folder').create(recursive: true);
      final name = file.uri.pathSegments.last;
      final header = ext.endsWith('h');
      final path = '$folder/${header ? name : 'design.$ext'}';
      await file.copy('${work.path}/$path');
      if (!header) sources.add(path);
      includes.add('-I$folder');
    }
    await File('${work.path}/board.sv').writeAsString(project.siriusWrapper);
    await File('${work.path}/model.ys').writeAsString('''
read_slang --top arclab_poc ${includes.join(' ')} ${sources.join(' ')} board.sv
hierarchy -check -top arclab_poc
proc
flatten
opt -nosdff -nodffe
memory
opt -nosdff -nodffe
opt -nosdff -nodffe
write_json model.json
''');
    onStatus?.call('Elaborando RTL · Yosys');
    final elaborator = await _launch(
      '$yosysRoot/bin/yosys.exe',
      ['-Q', '-q', '-m', 'slang', '-s', 'model.ys'],
      work,
      environment: {
        'PATH':
            '$yosysRoot/bin;$yosysRoot/lib;${Platform.environment['PATH'] ?? ''}',
      },
    );
    final output = elaborator.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    final errors = elaborator.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    final code = await elaborator.exitCode.timeout(const Duration(minutes: 2));
    log = '${await output}\n${await errors}';
    if (code != 0) {
      final ip = project.ip.map((core) => core.description).join(', ');
      final hint = ip.isEmpty
          ? ''
          : '\nIP detectadas: $ip. Sirius requiere RTL compatible y accesible.';
      throw StateError('Falló la elaboración RTL.$hint\n$log');
    }
    final json = await File('${work.path}/model.json').readAsString();
    final model = generateSiriusC(jsonDecode(json) as Map<String, dynamic>);
    await File('${work.path}/board.c').writeAsString(model);
    final bin = '$msysRoot/ucrt64/bin';
    final toolchain = {'PATH': '$bin;${Platform.environment['PATH'] ?? ''}'};
    onStatus?.call('Compilando modelo C · Sirius');
    final compiler = await _launch(
      '$bin/gcc.exe',
      ['-std=c11', '-O3', '-march=native', 'board.c', '-o', 'sirius_board.exe'],
      work,
      environment: toolchain,
    );
    final compilerOutput = compiler.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    final compilerErrors = compiler.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    final compileCode = await compiler.exitCode.timeout(
      const Duration(minutes: 5),
    );
    log += '${await compilerOutput}\n${await compilerErrors}';
    if (compileCode != 0) {
      throw StateError('Falló la compilación de Sirius.\n$log');
    }
    onStatus?.call('Iniciando Sirius');
    final runner = await _launch(
      '${work.path}/sirius_board.exe',
      [],
      work,
      environment: toolchain,
    );
    runner.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen((
      message,
    ) {
      log += message;
    });
    _replies = StreamIterator(
      runner.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    return exchange(switches: 0);
  }

  Future<Process> _launch(
    String exe,
    List<String> args,
    Directory work, {
    Map<String, String>? environment,
  }) async {
    if (_closed) throw StateError('Sesión cerrada.');
    final process = await Process.start(
      exe,
      args,
      workingDirectory: work.path,
      environment: environment,
    );
    if (_closed) {
      process.kill();
      throw StateError('Sesión cerrada.');
    }
    return _process = process;
  }

  @override
  Future<XsimState> exchange({
    required int switches,
    int buttons = 0,
    int? cycles,
  }) async {
    final process = _process;
    final replies = _replies;
    if (_closed || process == null || replies == null || _busy) {
      throw StateError('Sirius no está listo.');
    }
    final count = cycles ?? 262144;
    if (switches < 0 ||
        switches > 65535 ||
        buttons < 0 ||
        buttons > 31 ||
        count < 1 ||
        count > 16000000) {
      throw ArgumentError('Estímulo fuera de rango.');
    }
    _busy = true;
    try {
      final timer = Stopwatch()..start();
      final wave = generator;
      if (wave != null &&
          (wave.bit < 0 ||
              wave.bit > 15 ||
              wave.hz < 1 ||
              wave.hz > 1000000 ||
              wave.duty < 1 ||
              wave.duty > 99 ||
              !project.hasSwitch(wave.bit))) {
        throw ArgumentError('Configuración del generador fuera de rango.');
      }
      final period = wave == null ? 0 : (100000000 / wave.hz).round();
      final high = wave == null ? 0 : (period * wave.duty / 100).round();
      process.stdin.writeln(
        '$switches $buttons $count ${captureVga ? 1 : 0} ${wave?.bit ?? 0} $period $high',
      );
      await process.stdin.flush();
      if (!await replies.moveNext().timeout(const Duration(seconds: 30))) {
        throw StateError('Sirius cerró el canal.\n$log');
      }
      final fields = replies.current.split('|');
      if (fields.length != 8) {
        throw const FormatException('Respuesta de Sirius inválida.');
      }
      final digits = fields[2]
          .split(',')
          .map(int.parse)
          .toList(growable: false);
      if (digits.length != 4) throw const FormatException('Display inválido.');
      return XsimState(
        int.parse(fields[7]),
        int.parse(fields[1]),
        List.unmodifiable(digits),
        '${int.parse(fields[0]) * 10} ns',
        count,
        int.parse(fields[3]),
        timer.elapsedMicroseconds,
        probeBits: int.parse(fields[4]),
        vgaSample: int.parse(fields[5]),
        vgaFrame: fields[6].isEmpty ? null : fields[6],
      );
    } finally {
      _busy = false;
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _process?.kill();
    await _replies?.cancel();
  }
}
