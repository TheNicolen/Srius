import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'basys3_project.dart';

class XsimState {
  final int switches;
  final int leds;
  final List<int> segments;
  final String time;
  final int cycles;
  final int engineMicros;
  final int requestMicros;
  final int? probeBits;
  final int? vgaSample;
  final String? vgaFrame;
  const XsimState(
    this.switches,
    this.leds,
    this.segments,
    this.time,
    this.cycles,
    this.engineMicros,
    this.requestMicros, {
    this.probeBits,
    this.vgaSample,
    this.vgaFrame,
  });
}

abstract interface class BoardSimulationSession {
  Directory? get directory;
  String get log;
  Future<XsimState> start();
  Future<XsimState> exchange({
    required int switches,
    int buttons = 0,
    int? cycles,
  });
  Future<void> close();
}

/// Sesión persistente de XSim; el HDL es la única fuente de las salidas.
class XsimSession implements BoardSimulationSession {
  final String binPath;
  final String? designSource;
  final Basys3Project? project;
  final int sampleCycles;
  final void Function(String)? onStatus;
  final Directory? sessionRoot;
  Directory? directory;
  Process? _process;
  Future<int>? _exit;
  int? _exitCode;
  int _sequence = 0;
  bool _busy = false;
  bool _closed = false;
  String _log = '';

  XsimSession({
    required this.binPath,
    this.designSource,
    this.project,
    this.sampleCycles = 16381,
    this.onStatus,
    this.sessionRoot,
  });
  String get log => _log;
  String get _root => directory!.path;

  void _record(String text) {
    _log += text;
    if (_log.length > 40000) _log = _log.substring(_log.length - 40000);
  }

  static Future<String?> discover() async {
    for (final root in [
      'C:/AMDDesignTools',
      'C:/Xilinx',
      'D:/AMDDesignTools',
      'D:/Xilinx',
    ]) {
      final folder = Directory(root);
      if (!await folder.exists()) continue;
      final versions = await folder
          .list()
          .where((e) => e is Directory)
          .toList();
      versions.sort((a, b) => b.path.compareTo(a.path));
      for (final version in versions) {
        for (final bin in [
          '${version.path}/Vivado/bin',
          '${version.path}/bin',
        ]) {
          if (await File('$bin/xsim.bat').exists()) return bin;
        }
      }
    }
    return null;
  }

  Future<void> _compile(String tool, List<String> args) async {
    final process = await Process.start(
      '$binPath/$tool.bat',
      args,
      workingDirectory: _root,
      runInShell: true,
      environment: {'TMP': _root, 'TEMP': _root},
    );
    final out = process.stdout.transform(utf8.decoder).listen(_record);
    final err = process.stderr.transform(utf8.decoder).listen(_record);
    try {
      final code = await process.exitCode.timeout(const Duration(minutes: 2));
      if (code != 0) throw StateError('$tool terminó con código $code.\n$_log');
    } on TimeoutException {
      await _killTree(process);
      rethrow;
    } finally {
      await out.cancel();
      await err.cancel();
    }
  }

  Future<XsimState> start() async {
    if (directory != null || _closed)
      throw StateError('Sesión ya iniciada o cerrada.');
    for (final tool in ['xvlog', 'xelab', 'xsim']) {
      if (!await File('$binPath/$tool.bat').exists()) {
        throw StateError('No se encontró $tool.bat en $binPath');
      }
    }
    final parent = sessionRoot ?? Directory.systemTemp;
    await parent.create(recursive: true);
    directory = await parent.createTemp('arclab_xsim_');
    final wrapper = project?.wrapper ?? "$_hdl\n$designSource";
    await File('$_root/prototype.sv').writeAsString(wrapper);
    final sources = <String>[];
    final includeDirs = <String>[];
    for (final (index, file) in (project?.files ?? <File>[]).indexed) {
      final dir = 'rtl/$index';
      await Directory('$_root/$dir').create(recursive: true);
      final extension = file.path.split('.').last.toLowerCase();
      final name = extension.endsWith('h')
          ? file.uri.pathSegments.last
          : 'design.$extension';
      if (!RegExp(r'^[a-zA-Z0-9_.-]+$').hasMatch(name)) {
        throw FormatException('Nombre de cabecera no compatible: $name');
      }
      await file.copy('$_root/$dir/$name');
      includeDirs.addAll(['-i', dir]);
      if (!extension.endsWith('h')) sources.add('$dir/$name');
    }
    await File('$_root/bridge.tcl').writeAsString(
      _tcl
          .replaceFirst(
            'FORCE_SWITCHES',
            project == null ||
                    project!.pins.keys.any((pin) => pin.startsWith('sw['))
                ? '1'
                : '0',
          )
          .replaceFirst(
            'FORCE_BUTTONS',
            project != null &&
                    project!.pins.keys.any((pin) => pin.startsWith('buttons['))
                ? '1'
                : '0',
          ),
    );
    onStatus?.call('Compilando');
    await _compile('xvlog', [
      '--sv',
      ...includeDirs,
      ...sources,
      'prototype.sv',
    ]);
    await _compile('xelab', [
      'arclab_poc',
      '-s',
      'arclab_snapshot',
      '-debug',
      'typical',
    ]);
    if (_closed) throw StateError('Sesión cancelada.');
    onStatus?.call('Iniciando XSim');
    _process = await Process.start(
      '$binPath/xsim.bat',
      ['arclab_snapshot', '-tclbatch', 'bridge.tcl'],
      workingDirectory: _root,
      runInShell: true,
      environment: {'TMP': _root, 'TEMP': _root},
    );
    _process!.stdout.transform(utf8.decoder).listen(_record);
    _process!.stderr.transform(utf8.decoder).listen(_record);
    _exit = _process!.exitCode.then((code) {
      _exitCode = code;
      return code;
    });
    await _waitFor(File('$_root/ready'), const Duration(seconds: 90));
    return exchange(switches: 0);
  }

  Future<void> _waitFor(File file, Duration limit) async {
    final timer = Stopwatch()..start();
    while (!await file.exists()) {
      if (_closed) throw StateError('Sesión cerrada.');
      if (_exitCode != null)
        throw StateError('XSim terminó ($_exitCode).\n$_log');
      if (timer.elapsed > limit)
        throw TimeoutException('XSim no respondió.\n$_log');
      await Future<void>.delayed(const Duration(milliseconds: 3));
    }
  }

  Future<XsimState> exchange({
    required int switches,
    int buttons = 0,
    int? cycles,
  }) async {
    if (_process == null || _closed)
      throw StateError('XSim no está conectado.');
    if (_busy) throw StateError('Hay una operación pendiente.');
    if (switches < 0 ||
        switches > 65535 ||
        buttons < 0 ||
        buttons > 31 ||
        sampleCycles < 1 ||
        sampleCycles > 1000000) {
      throw ArgumentError('Estímulo fuera de rango.');
    }
    _busy = true;
    try {
      final budget = project == null ? 4 : (cycles ?? sampleCycles * 4);
      final interval = project == null ? 1 : sampleCycles;
      if (budget < 1 || budget > 16000000)
        throw ArgumentError('Tramo fuera de rango.');
      final timer = Stopwatch()..start();
      final id = ++_sequence;
      final response = File('$_root/response_$id.txt');
      final pending = File('$_root/request.tmp');
      await pending.writeAsString(
        '$id $switches $buttons $budget $interval',
        flush: false,
      );
      await pending.rename('$_root/request.txt');
      await _waitFor(response, const Duration(seconds: 15));
      final fields = (await response.readAsString()).trim().split('|');
      try {
        await response.delete();
      } on FileSystemException {
        // A transient Windows lock on an archived reply must not stop XSim.
      }
      if (fields[0] != '$id' || fields[1] != 'OK') {
        throw StateError('XSim: ${fields.skip(2).join('|')}');
      }
      return XsimState(
        switches,
        int.parse(fields[2]),
        List.unmodifiable(fields[3].split(',').map(int.parse)),
        fields[4],
        budget,
        int.parse(fields[5]),
        timer.elapsedMicroseconds,
      );
    } finally {
      _busy = false;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (_process != null && _exitCode == null) {
      await File('$_root/stop').writeAsString('stop');
      try {
        await _exit!.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        await _killTree(_process!);
      }
    }
    if (directory != null) await File('$_root/session.log').writeAsString(_log);
  }

  static Future<void> _killTree(Process process) async {
    if (Platform.isWindows) {
      await Process.run('taskkill', ['/PID', '${process.pid}', '/T', '/F']);
    } else {
      process.kill();
    }
  }

  static const _hdl = r'''
`timescale 1ns/1ps
module arclab_poc;
  reg clk = 0;
  always #5 clk = ~clk;
  reg [15:0] sw = 0;
  reg [4:0] buttons = 0;
  wire [15:0] led;
  wire [6:0] seg;
  wire [3:0] an;
  wire dp;
  basys3_adder #(.SCAN_CYCLES(1)) dut(clk, sw, led, seg, an, dp);
endmodule
''';

  static const _tcl = r'''
proc atomic_write {path value} {
    set f [open "${path}.tmp" w]
    puts $f $value
    close $f
    file rename -force "${path}.tmp" $path
}
set previous_sw -1
set previous_buttons -1
set simulated_cycles 0
set digits {127 127 127 127}
set last_seen {-1 -1 -1 -1}
set until_sample 0
atomic_write ready READY
while {![file exists stop]} {
    if {![file exists request.txt]} { after 3; continue }
    # Windows may briefly lock a file just after it has been renamed.
    if {[catch {open request.txt r} f]} { after 8; continue }
    set request [string trim [read $f]]
    close $f
    if {[catch {file delete request.txt}]} { after 8; continue }
    lassign $request id sw buttons cycles interval
    if {![string is integer -strict $id]} { continue }
    if {[catch {
        if {[llength $request] != 5 || ![string is integer -strict $sw] || $sw < 0 || $sw > 65535} {
            error "Estímulo fuera de rango"
        }
        set started [clock microseconds]
        if {FORCE_SWITCHES && $sw != $previous_sw} {
            add_force /arclab_poc/sw -radix unsigned $sw
            set previous_sw $sw
        }
        if {FORCE_BUTTONS && $buttons != $previous_buttons} {
            add_force /arclab_poc/buttons -radix unsigned $buttons
            set previous_buttons $buttons
        }
        set remaining $cycles
        while {$remaining > 0} {
            if {$until_sample <= 0} { set until_sample $interval }
            set step [expr {min($remaining, $until_sample)}]
            run [expr {$step * 10}] ns
            incr simulated_cycles $step
            incr remaining -$step
            incr until_sample -$step
            if {$until_sample > 0} { continue }
            set anodes [get_value -radix unsigned /arclab_poc/an]
            set segments [get_value -radix unsigned /arclab_poc/seg]
            if {![string is integer -strict $anodes] || ![string is integer -strict $segments]} { continue }
            for {set digit 0} {$digit < 4} {incr digit} {
                if {($anodes & (1 << $digit)) == 0} {
                    lset digits $digit $segments
                    lset last_seen $digit $simulated_cycles
                }
            }
        }
        for {set digit 0} {$digit < 4} {incr digit} {
            if {$simulated_cycles - [lindex $last_seen $digit] > 16 * $interval} {
                lset digits $digit 127
            }
        }
        set raw_leds [get_value -radix bin /arclab_poc/led]
        regsub -all -nocase {[xz]} $raw_leds 0 raw_leds
        if {[scan $raw_leds %b leds] != 1} { error "Salida LED no válida" }
        set response "$id|OK|$leds|[join $digits ,]|[current_time]|[expr {[clock microseconds] - $started}]"
    } problem]} {
        set response "$id|ERROR|$problem"
    }
    atomic_write "response_${id}.txt" $response
}
quit
''';
}
