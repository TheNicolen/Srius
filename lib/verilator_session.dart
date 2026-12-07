import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'basys3_project.dart';
import 'xsim_session.dart';

/// Runs a compiled board model over stdin/stdout.
class VerilatorSession implements BoardSimulationSession {
  VerilatorSession({
    required this.msysRoot,
    required this.bridgeSource,
    required this.sessionRoot,
    this.project,
    this.designSource,
    this.onStatus,
  });

  final String msysRoot;
  final String bridgeSource;
  final Directory sessionRoot;
  final Basys3Project? project;
  final String? designSource;
  final void Function(String)? onStatus;

  @override
  Directory? directory;
  Process? _building;
  Process? _runner;
  StreamIterator<String>? _replies;
  StreamSubscription<String>? _errors;
  bool _closed = false;
  bool _busy = false;
  String _log = '';

  @override
  String get log => _log;

  static Future<bool> available(String root) async =>
      await File('$root/ucrt64/bin/verilator_bin.exe').exists() &&
      await File('$root/ucrt64/bin/g++.exe').exists() &&
      await File('$root/ucrt64/share/verilator/include/verilated.h').exists();

  static Future<String?> discover() async {
    for (final root in [
      Platform.environment['ARCLAB_MSYS2_ROOT'],
      'C:/msys64',
      'D:/msys64',
      if (Platform.environment['USERPROFILE'] case final home?)
        '$home/Documents/Codex/msys64',
    ]) {
      if (root != null && await available(root)) return root;
    }
    return null;
  }

  void _record(String value) {
    _log += value;
    if (_log.length > 40000) _log = _log.substring(_log.length - 40000);
  }

  @override
  Future<XsimState> start() async {
    if (_closed || directory != null) throw StateError('Sesión ya utilizada.');
    if (!await available(msysRoot)) {
      throw StateError('Selecciona una raíz MSYS2 con Verilator y GCC UCRT64.');
    }
    final bin = '$msysRoot/ucrt64/bin';
    final runtime = '$msysRoot/ucrt64/share/verilator';
    final working = await sessionRoot.create(recursive: true);
    final build = directory = await working.createTemp('arclab_verilator_');
    final environment = {
      'PATH': '$bin;${Platform.environment['PATH'] ?? ''}',
      'VERILATOR_ROOT': runtime,
      'TMP': build.path,
      'TEMP': build.path,
    };
    final wrapper =
        project?.externalWrapper ??
        '''
`timescale 1ns/1ps
${Basys3Project.externalPorts}
  basys3_adder #(.SCAN_CYCLES(1)) dut(clk, sw, led, seg, an, dp);
endmodule
$designSource
''';
    await File('${build.path}/arclab_poc.sv').writeAsString(wrapper);
    await File('${build.path}/bridge.cpp').writeAsString(bridgeSource);
    final sources = <String>[];
    final includes = <String>[];
    for (final (index, file) in (project?.files ?? <File>[]).indexed) {
      final extension = file.path.split('.').last.toLowerCase();
      final dir = 'rtl/$index';
      await Directory('${build.path}/$dir').create(recursive: true);
      final header = extension.endsWith('h');
      final target =
          '$dir/${header ? file.uri.pathSegments.last : 'design.$extension'}';
      await file.copy('${build.path}/$target');
      if (!header) sources.add(target);
      includes.add('-I$dir');
    }

    Future<void> compile(String executable, List<String> args) async {
      if (_closed) throw StateError('Sesión cerrada.');
      final process = await Process.start(
        executable,
        args,
        workingDirectory: build.path,
        environment: environment,
      );
      _building = process;
      final output = process.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .join();
      final errors = process.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .join();
      try {
        if (_closed) await _terminate(process);
        final code = await process.exitCode.timeout(const Duration(minutes: 5));
        final messages = '${await output}\n${await errors}\n';
        _record(messages);
        final buildLog = File('${build.path}/build.log');
        await buildLog.writeAsString(messages, mode: FileMode.append);
        if (code != 0) {
          throw StateError(
            'Falló ${File(executable).uri.pathSegments.last}. Revisa ${buildLog.path}',
          );
        }
      } on TimeoutException {
        await _terminate(process);
        rethrow;
      } finally {
        _building = null;
      }
    }

    final timer = Stopwatch()..start();
    onStatus?.call('Preparando Verilator');
    await compile('$bin/verilator_bin.exe', [
      '--cc',
      '--no-timing',
      '-O3',
      '-Wno-fatal',
      '--top-module',
      'arclab_poc',
      ...includes,
      ...sources,
      'arclab_poc.sv',
    ]);
    // With an external 100 MHz clock, timed RTL requires XSim.
    if (_log.contains('%Warning-STMTDLY') ||
        _log.contains('%Warning-ASSIGNDLY')) {
      throw StateError('El diseño contiene retardos. Selecciona XSim.');
    }
    final generated = await Directory('${build.path}/obj_dir')
        .list()
        .where((entry) => entry.path.endsWith('.cpp'))
        .map((entry) => entry.path)
        .toList();
    generated.sort();
    onStatus?.call('Compilando modelo C++');
    await compile('$bin/g++.exe', [
      '-std=c++20',
      '-O3',
      '-pthread',
      '-DVL_TIME_CONTEXT',
      '-Iobj_dir',
      '-I$runtime/include',
      '-I$runtime/include/vltstd',
      'bridge.cpp',
      ...generated,
      for (final file in ['verilated', 'verilated_threads'])
        '$runtime/include/$file.cpp',
      '-o',
      'arclab_model.exe',
    ]);
    _record('Compilación: ${timer.elapsedMilliseconds} ms\n');
    if (_closed) throw StateError('Sesión cerrada.');
    final process = await Process.start(
      '${build.path}/arclab_model.exe',
      [],
      workingDirectory: build.path,
      environment: environment,
    );
    _runner = process;
    if (_closed) {
      process.kill();
      throw StateError('Sesión cerrada.');
    }
    _errors = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(_record);
    _replies = StreamIterator(
      process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    return exchange(switches: 0);
  }

  @override
  Future<XsimState> exchange({
    required int switches,
    int buttons = 0,
    int? cycles,
  }) async {
    final runner = _runner;
    final replies = _replies;
    if (_closed || runner == null || replies == null || _busy) {
      throw StateError('Verilator no está listo.');
    }
    final count = project == null ? 4 : (cycles ?? 262144);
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
      runner.stdin.writeln('$switches $buttons $count');
      await runner.stdin.flush();
      if (!await replies.moveNext().timeout(const Duration(seconds: 15))) {
        throw StateError('Verilator cerró el canal.\n$_log');
      }
      final fields = replies.current.split('|');
      if (fields.length != 4)
        throw const FormatException('Respuesta de Verilator inválida.');
      final elapsed = int.parse(fields[0]) * 10;
      final digits = fields[2]
          .split(',')
          .map(int.parse)
          .toList(growable: false);
      if (digits.length != 4) throw const FormatException('Display inválido.');
      return XsimState(
        switches,
        int.parse(fields[1]),
        List.unmodifiable(digits),
        '$elapsed ns',
        count,
        int.parse(fields[3]),
        timer.elapsedMicroseconds,
      );
    } finally {
      _busy = false;
    }
  }

  static Future<void> _terminate(Process process) async {
    if (Platform.isWindows) {
      await Process.run('taskkill', ['/PID', '${process.pid}', '/T', '/F']);
    } else {
      process.kill();
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final building = _building;
    if (building != null) await _terminate(building);
    final runner = _runner;
    if (runner != null) {
      runner.kill();
      await _replies?.cancel();
      await _errors?.cancel();
    }
  }
}
