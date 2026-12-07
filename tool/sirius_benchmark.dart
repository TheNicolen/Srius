import 'dart:io';

import 'package:sirius_engine/basys3_project.dart';
import 'package:sirius_engine/sirius_session.dart';
import 'package:sirius_engine/verilator_session.dart';
import 'package:sirius_engine/xsim_session.dart';

Future<void> main(List<String> args) async {
  if (args.length != 1) {
    throw ArgumentError('Uso: dart tool/sirius_benchmark.dart proyecto.xpr');
  }
  final project = await Basys3Project.load(args.single);
  final msys = await SiriusSession.discoverMsys2();
  final verilatorMsys = await VerilatorSession.discover();
  final yosys = await SiriusSession.discoverYosys();
  if (msys == null || verilatorMsys == null || yosys == null) {
    throw StateError(
      'Se requieren MSYS2 con Verilator y GCC, y Yosys con Slang.',
    );
  }
  final repo = File.fromUri(Platform.script).parent.parent;
  final root = await Directory.systemTemp.createTemp('arclab_benchmark_');
  final sessions = <String, BoardSimulationSession>{
    'Verilator': VerilatorSession(
      msysRoot: verilatorMsys,
      project: project,
      sessionRoot: root,
      bridgeSource: await File(
        '${repo.path}/assets/verilator_bridge.cpp',
      ).readAsString(),
    ),
    'Sirius': SiriusSession(
      msysRoot: msys,
      yosysRoot: yosys,
      project: project,
      sessionRoot: root,
    ),
  };
  final engineTimes = {for (final name in sessions.keys) name: <int>[]};
  final requestTimes = {for (final name in sessions.keys) name: <int>[]};
  const batch = 1200000;
  const masks = [8, 0, 1, 0, 2, 0, 4, 0];
  try {
    for (final entry in sessions.entries) {
      final timer = Stopwatch()..start();
      await entry.value.start();
      stdout.writeln('${entry.key} inicio: ${timer.elapsedMilliseconds} ms');
    }
    var mismatches = 0;
    for (final (index, mask) in masks.indexed) {
      final states = <XsimState>[];
      for (final entry in sessions.entries) {
        final state = await entry.value.exchange(
          switches: 0,
          buttons: mask,
          cycles: batch,
        );
        engineTimes[entry.key]!.add(state.engineMicros);
        requestTimes[entry.key]!.add(state.requestMicros);
        states.add(state);
        stdout.writeln(
          '${entry.key} botón=$mask t=${state.time} LED=${state.leds} 7seg=${state.segments} motor=${state.engineMicros} us ida/vuelta=${state.requestMicros} us',
        );
      }
      if (states[0].time != states[1].time ||
          states[0].leds != states[1].leds ||
          states[0].segments.join(',') != states[1].segments.join(',')) {
        mismatches++;
      }
      if (index == masks.length - 1 &&
          project.top == 'pingpong_top' &&
          states.any((state) => state.segments.join(',') != '64,63,63,121')) {
        mismatches++;
        stdout.writeln('Resultado esperado: marcador 1--0.');
      }
    }
    for (final name in sessions.keys) {
      final engine = engineTimes[name]!.reduce((a, b) => a + b);
      final requests = requestTimes[name]!..sort();
      final median = (requests[3] + requests[4]) / 2000;
      stdout.writeln(
        '$name: ${(batch * masks.length / engine).toStringAsFixed(3)} M ciclos/s; mediana ida/vuelta ${median.toStringAsFixed(2)} ms.',
      );
    }
    if (mismatches != 0) throw StateError('$mismatches diferencias.');
    stdout.writeln('Salida equivalente en ${masks.length} puntos de muestreo.');
  } finally {
    await Future.wait(sessions.values.map((session) => session.close()));
  }
}
