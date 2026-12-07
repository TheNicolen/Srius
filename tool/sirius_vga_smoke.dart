import 'dart:convert';
import 'dart:io';

import 'package:sirius_engine/basys3_project.dart';
import 'package:sirius_engine/sirius_session.dart';
import 'package:sirius_engine/verilator_session.dart';

Future<void> main(List<String> args) async {
  final project = await Basys3Project.load(args.single);
  final msys = await VerilatorSession.discover();
  final yosys = await SiriusSession.discoverYosys();
  if (msys == null || yosys == null) throw StateError('Falta GCC o Yosys.');
  final session = SiriusSession(
    msysRoot: msys,
    yosysRoot: yosys,
    project: project,
    sessionRoot: await Directory.systemTemp.createTemp('arclab_vga_test_'),
  )..captureVga = true;
  const frameCycles = 800 * 525 * 4;
  Future<void> verify(int x, int y, int cycles) async {
    final state = await session.exchange(switches: 0, cycles: cycles);
    final frame = state.vgaFrame;
    if (frame == null) throw StateError('No llegó un cuadro VGA completo.');
    final packed = base64Decode(frame);
    var pixels = 0;
    var hits = 0;
    for (var i = 0; i < packed.length; i += 3) {
      for (final color in [
        (packed[i] << 4) | (packed[i + 1] >> 4),
        ((packed[i + 1] & 15) << 8) | packed[i + 2],
      ]) {
        final px = pixels % 640, py = pixels ~/ 640;
        final inSquare = px >= x && px < x + 32 && py >= y && py < y + 32;
        if (color == 0xcf3) hits++;
        if (color != (inSquare ? 0xcf3 : 0x421)) {
          throw StateError(
            'Píxel inesperado ($px,$py): ${color.toRadixString(16)}.',
          );
        }
        pixels++;
      }
    }
    if (pixels != 640 * 480 || hits != 1024)
      throw StateError('Cuadro incompleto.');
    stdout.writeln('Cuadrado de 32 × 32 confirmado en ($x,$y).');
  }

  try {
    await session.start();
    await verify(304, 224, frameCycles * 3);
    for (final (button, x, y) in [
      (4, 312, 224),
      (8, 312, 216),
      (2, 304, 216),
      (16, 304, 224),
      (1, 304, 224),
    ]) {
      const pulse = 120000;
      await session.exchange(switches: 0, buttons: button, cycles: pulse);
      await verify(x, y, frameCycles * 2 - pulse);
    }
  } finally {
    await session.close();
  }
}
