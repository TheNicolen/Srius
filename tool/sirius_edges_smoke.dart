import 'dart:io';

import 'package:sirius_engine/basys3_project.dart';
import 'package:sirius_engine/sirius_session.dart';
import 'package:sirius_engine/verilator_session.dart';

Future<void> main() async {
  final msys = await VerilatorSession.discover();
  final yosys = await SiriusSession.discoverYosys();
  if (msys == null || yosys == null) {
    throw StateError('Se requieren MSYS2 y OSS CAD Suite con Slang.');
  }
  final dir = await Directory.systemTemp.createTemp('sirius_edges_');
  await File('${dir.path}/edge.sv').writeAsString(r'''
module edge_probe(input logic clk, input logic [15:0] sw,
                  output logic [15:0] led, output logic h, output logic v, output logic ja1, output logic [3:0] dac);
  wire signed [3:0] a = sw[3:0];
  wire [6:0] n = sw[10:4];
  wire [3:0] l = a << n;
  wire [3:0] r = a >>> n;
  wire [3:0] u = $unsigned(a) >> n;
  wire [3:0] b = sw[14:11];
  wire [2:0] pick = sw[3:0] >> n;
  logic [15:0] rising = 0;
  logic [15:0] falling = 0;
  always_ff @(posedge clk) rising <= {l, r, u, a < $signed(b), a >= $signed(b), pick[0], a[3:0] <= b};
  always_ff @(negedge clk) falling <= rising;
  assign led = falling;
  assign h = falling[0];
  assign v = 1'b1;
  assign ja1 = falling[3];
  assign dac = sw[3:0];
endmodule
''');
  await File('${dir.path}/clk.xci').writeAsString(
    '{"ip_inst":{"xci_name":"board_clocks","component_reference":"xilinx.com:ip:clk_wiz:6.0"}}',
  );
  await File('${dir.path}/fft.xci').writeAsString(
    '<spirit:design xmlns:spirit="urn:spirit"><spirit:componentRef spirit:name="xfft"/></spirit:design>',
  );
  final ports = StringBuffer(
    'set_property PACKAGE_PIN W5 [get_ports clk]\n'
    'set_property PACKAGE_PIN P19 [get_ports h]\n'
    'set_property PACKAGE_PIN R19 [get_ports v]\n'
    'set_property PACKAGE_PIN J1 [get_ports ja1]\n'
    'set_property PACKAGE_PIN A14 [get_ports {dac[0]}]\n'
    'set_property PACKAGE_PIN A16 [get_ports {dac[1]}]\n'
    'set_property PACKAGE_PIN B15 [get_ports {dac[2]}]\n'
    'set_property PACKAGE_PIN B16 [get_ports {dac[3]}]\n',
  );
  for (final entry in Basys3Project.pinesBasys3.entries) {
    if (entry.value.startsWith('sw[') || entry.value.startsWith('led[')) {
      ports.writeln(
        'set_property PACKAGE_PIN ${entry.key} [get_ports {${entry.value}}]',
      );
    }
  }
  await File('${dir.path}/pins.xdc').writeAsString(ports.toString());
  final xpr = await File('${dir.path}/edge.xpr').writeAsString('''
<Project><FileSets>
<FileSet Name="sources_1"><File Path="edge.sv"/>
<Config><Option Name="TopModule" Val="edge_probe"/></Config></FileSet>
<FileSet Name="board_clocks" Type="BlockSrcs"><File Path="clk.xci"/></FileSet>
<FileSet Name="fft" Type="BlockSrcs"><File Path="fft.xci"/></FileSet>
<FileSet Name="constrs_1"><File Path="pins.xdc"/></FileSet>
</FileSets></Project>
''');
  final project = await Basys3Project.load(xpr.path);
  if (project.vgaPins['hsync'] != 'h' ||
      project.ip.map((ip) => ip.core).join(',') != 'clk_wiz,xfft') {
    throw StateError('Inventario de IP y VGA incorrecto.');
  }
  final session = SiriusSession(
    project: project,
    msysRoot: msys,
    yosysRoot: yosys,
    sessionRoot: dir,
  );
  try {
    await session.start();
    for (final a in [0, 3, 7, 8, 9, 15]) {
      for (final n in [0, 1, 3, 4, 63, 64, 127]) {
        for (final b in [0, 3, 7, 8, 9, 15]) {
          final signedA = a < 8 ? a : a - 16;
          final signedB = b < 8 ? b : b - 16;
          final left = n < 4 ? (a << n) & 15 : 0;
          final right = n < 4 ? (signedA >> n) & 15 : (signedA < 0 ? 15 : 0);
          final unsigned = n < 4 ? a >> n : 0;
          final expected =
              (left << 12) |
              (right << 8) |
              (unsigned << 4) |
              ((signedA < signedB ? 1 : 0) << 3) |
              ((signedA >= signedB ? 1 : 0) << 2) |
              ((unsigned & 1) << 1) |
              (a <= b ? 1 : 0);
          final state = await session.exchange(
            switches: a | (n << 4) | (b << 11),
            cycles: 1,
          );
          if (state.leds != expected ||
              state.probeBits != (((expected >> 3) & 1) | (a << 8)) ||
              state.vgaSample != (8192 | ((expected & 1) << 12))) {
            throw StateError(
              'A=$a, B=$b, n=$n: LED=${state.leds} esperado=$expected.',
            );
          }
        }
      }
    }
    stdout.writeln(
      '252 estímulos de un ciclo correctos; IP detectadas y señales PMOD y VGA verificadas.',
    );
    const startCycle = 262144 + 252;
    session.generator = (bit: 0, hz: 1000000, duty: 25);
    for (var cycle = startCycle; cycle < startCycle + 220; cycle++) {
      final expected = cycle % 100 < 25 ? 11 : 10;
      final state = await session.exchange(switches: 10, cycles: 1);
      final dac = ((state.probeBits ?? 0) >> 8) & 15;
      if (state.switches != expected || dac != expected) {
        throw StateError('Generador o DAC incorrecto en el ciclo $cycle.');
      }
    }
    session.generator = null;
    final manual = await session.exchange(switches: 6, cycles: 1);
    if (manual.switches != 6 || ((manual.probeBits! >> 8) & 15) != 6) {
      throw StateError('El switch no recuperó el control manual.');
    }
    stdout.writeln('220 ciclos de pulso y lectura del DAC por JB verificados.');
  } finally {
    await session.close();
  }
}
