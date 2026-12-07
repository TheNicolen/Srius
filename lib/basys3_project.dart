import 'dart:convert';
import 'dart:io';
import 'package:xml/xml.dart';

class VivadoIp {
  const VivadoIp(this.name, this.core);

  final String name;
  final String core;

  String get label => switch (core) {
    'clk_wiz' => 'Clocking Wizard',
    'xfft' => 'FFT',
    'v_tc' => 'Video Timing Controller',
    'v_axi4s_vid_out' => 'AXI4-Stream to Video Out',
    'v_vid_in_axi4s' => 'Video In to AXI4-Stream',
    _ => core,
  };

  String get description => name == label ? label : '$name ($label)';

  static Future<VivadoIp> load(File file) async {
    final filename = file.uri.pathSegments.last;
    final fallback = filename.substring(0, filename.lastIndexOf('.'));
    if (filename.toLowerCase().endsWith('.xcix')) {
      return VivadoIp(fallback, 'contenedor XCIX');
    }
    final content = await file.readAsString();
    if (content.trimLeft().startsWith('{')) {
      final data = jsonDecode(content);
      final instance = data is Map ? data['ip_inst'] : null;
      if (instance is Map) {
        final name = instance['xci_name'];
        final reference = instance['component_reference'];
        if (reference is String) {
          return VivadoIp(name is String ? name : fallback, _core(reference));
        }
      }
    } else if (content.trimLeft().startsWith('<')) {
      final xml = XmlDocument.parse(content);
      for (final element in xml.descendants.whereType<XmlElement>()) {
        if (element.name.local != 'componentRef') continue;
        for (final attr in element.attributes) {
          if (attr.name.local == 'name')
            return VivadoIp(fallback, _core(attr.value));
        }
      }
    }
    return VivadoIp(fallback, 'IP');
  }

  static String _core(String ref) {
    final fields = ref.split(':');
    return (fields.length == 4 ? fields[2] : ref).toLowerCase();
  }
}

/// A Vivado RTL fileset and its physical Basys 3 connections.
class Basys3Project {
  Basys3Project._(
    this.name,
    this.top,
    this.files,
    this.pins,
    this.wrapper,
    this.ip,
    this.vgaPins,
    this.probePins,
    this.location,
  );

  final String name;
  final String top;
  final List<File> files;
  final Map<String, String> pins;
  final String wrapper;
  final List<VivadoIp> ip;
  final Map<String, String> vgaPins;
  final Map<String, String> probePins;
  final String location;

  String get siriusWrapper => _wrapper(
    top,
    {
      ...pins,
      ...probePins,
      ...vgaPins.map((key, value) => MapEntry(_vgaSignal(key), value)),
    },
    externalClock: true,
    instruments: true,
  );

  static const probeHeaders = ['JA', 'JB', 'JC', 'JXADC'];
  static const probeNumbers = [1, 2, 3, 4, 7, 8, 9, 10];
  static const probeGrounds = [5, 11];

  static String _vgaSignal(String signal) => 'vga_$signal';

  static String probeLabel(int bit) =>
      '${probeHeaders[bit ~/ 8]}${probeNumbers[bit % 8]}';

  String get externalWrapper => _wrapper(top, pins, externalClock: true);

  static Map<String, String> get pinesBasys3 => Map.unmodifiable(_boardPins);

  bool hasSwitch(int bit) => pins.containsKey('sw[$bit]');
  bool hasButton(int bit) => pins.containsKey('buttons[$bit]');

  static Future<Basys3Project> load(String path) async {
    final project = File(path).absolute;
    final xml = XmlDocument.parse(await project.readAsString());
    final sets = xml.findAllElements('FileSet');
    final design = sets.firstWhere(
      (set) => set.getAttribute('Name') == 'sources_1',
      orElse: () => throw const FormatException('Falta el conjunto sources_1.'),
    );
    final top = design
        .findAllElements('Option')
        .where((option) => option.getAttribute('Name') == 'TopModule')
        .firstOrNull
        ?.getAttribute('Val');
    if (top == null || !_identifier.hasMatch(top)) {
      throw const FormatException('Configura el módulo principal en Vivado.');
    }
    final files = <File>[];
    final headers = <String>{};
    final ip = <String, VivadoIp>{};
    for (final entry in [
      ...design.findElements('File'),
      for (final set in sets.where(
        (set) => set.getAttribute('Type') == 'BlockSrcs',
      ))
        ...set
            .findElements('File')
            .where(
              (file) => RegExp(
                r'\.xci[x]?$',
                caseSensitive: false,
              ).hasMatch(file.getAttribute('Path') ?? ''),
            ),
    ]) {
      final attrs = entry.findAllElements('Attr').toList();
      if (attrs.any(
        (a) =>
            a.getAttribute('Name') == 'UserDisabled' &&
            a.getAttribute('Val') == '1',
      ))
        continue;
      final raw = entry.getAttribute('Path') ?? '';
      if (RegExp(r'\.xci[x]?$', caseSensitive: false).hasMatch(raw)) {
        final file = await _file(project, entry);
        if (!ip.containsKey(file.path))
          ip[file.path] = await VivadoIp.load(file);
        continue;
      }
      final uses = attrs.where((a) => a.getAttribute('Name') == 'UsedIn');
      if (uses.isNotEmpty &&
          !uses.any((a) => a.getAttribute('Val') == 'simulation'))
        continue;
      final file = await _file(project, entry);
      final ext = file.path.split('.').last.toLowerCase();
      if (!['v', 'sv', 'vh', 'svh'].contains(ext)) {
        throw FormatException(
          'Fuente no compatible: ${file.uri.pathSegments.last}.',
        );
      }
      if (ext.endsWith('h') && !headers.add(file.uri.pathSegments.last)) {
        throw const FormatException(
          'Hay dos archivos de cabecera con el mismo nombre.',
        );
      }
      files.add(file);
    }
    if (!files.any(
      (file) => RegExp(r'\.(sv|v)$', caseSensitive: false).hasMatch(file.path),
    )) {
      throw const FormatException(
        'El proyecto no contiene RTL Verilog o SystemVerilog.',
      );
    }
    final pins = <String, String>{};
    final vgaPins = <String, String>{};
    final probePins = <String, String>{};
    for (final set in sets.where(
      (set) => set.getAttribute('Name') == 'constrs_1',
    )) {
      for (final entry in set.findElements('File')) {
        final file = await _file(project, entry);
        if (!file.path.toLowerCase().endsWith('.xdc')) continue;
        final xdc = (await file.readAsString())
            .replaceAll(RegExp(r'\\\r?\n'), ' ')
            .replaceAll(RegExp(r'^\s*#.*$', multiLine: true), '');
        for (final match in _assignment.allMatches(xdc)) {
          final physicalPin = match[1]!.toUpperCase();
          final signal = _boardPins[physicalPin];
          if (signal != null) pins[signal] = match[2]!;
          final vgaSignal = _vgaPins[physicalPin];
          if (vgaSignal != null) vgaPins[vgaSignal] = match[2]!;
          final probe = _probeBoardPins[physicalPin];
          if (probe != null) probePins[probe] = match[2]!;
        }
      }
    }
    if (pins.isEmpty && vgaPins.isEmpty && probePins.isEmpty) {
      throw const FormatException(
        'No se encontraron pines de Basys 3 en constrs_1.',
      );
    }
    return Basys3Project._(
      project.uri.pathSegments.last,
      top,
      List.unmodifiable(files),
      Map.unmodifiable(pins),
      _wrapper(top, pins),
      List.unmodifiable(ip.values),
      Map.unmodifiable(vgaPins),
      Map.unmodifiable(probePins),
      project.path,
    );
  }

  static Future<File> _file(File project, XmlElement entry) async {
    final raw = entry.getAttribute('Path') ?? '';
    final root = project.parent.path.replaceAll('\\', '/');
    final path = raw
        .replaceAll('\\', '/')
        .replaceAll(r'$PPRDIR', root)
        .replaceAll(
          r'$PSRCDIR',
          '$root/${project.uri.pathSegments.last.replaceFirst(RegExp(r'\.xpr$', caseSensitive: false), '')}.srcs',
        );
    final file = File(
      RegExp(r'^(?:[A-Za-z]:/|/)').hasMatch(path) ? path : '$root/$path',
    );
    if (!await file.exists()) throw FormatException('Falta el archivo $raw.');
    return file;
  }

  static final _identifier = RegExp(r'^[a-zA-Z_][a-zA-Z_0-9]*$');
  static final _assignment = RegExp(
    r'PACKAGE_PIN\s+([A-Z]\d+)\b[^\r\n;]*?\[get_ports\s+(?:\{\s*)?([a-zA-Z_]\w*(?:\[\d+\])?)\s*(?:\})?\s*\]',
    caseSensitive: false,
  );
  // Digilent Basys-3-Master.xdc, VGA Connector.
  static final _vgaPins = <String, String>{
    'P19': 'hsync',
    'R19': 'vsync',
    for (final (channel, pins) in [
      ('red', 'G19 H19 J19 N19'),
      ('green', 'J17 H17 G17 D17'),
      ('blue', 'N18 L18 K18 J18'),
    ])
      for (final (index, pin) in pins.split(' ').indexed)
        pin: '$channel[$index]',
  };

  static final _probeBoardPins = <String, String>{
    for (final (header, pins) in [
      'J1 L2 J2 G2 H1 K2 H2 G3',
      'A14 A16 B15 B16 A15 A17 C15 C16',
      'K17 M18 N17 P18 L17 M19 P17 R18',
      'J3 L3 M2 N2 K3 M3 M1 N1',
    ].indexed)
      for (final (offset, pin) in pins.split(' ').indexed)
        pin: 'probe[${header * 8 + offset}]',
  };

  static final _boardPins = <String, String>{
    'W5': 'clk',
    'V7': 'dp',
    for (final (signal, pins) in [
      ('sw', 'V17 V16 W16 W17 W15 V15 W14 W13 V2 T3 T2 R3 W2 U1 T1 R2'),
      ('buttons', 'U18 W19 T17 T18 U17'),
      ('led', 'U16 E19 U19 V19 W18 U15 U14 V14 V13 V3 W3 U3 P3 N3 P1 L1'),
      ('seg', 'W7 W6 U8 V8 U5 V5 U7'),
      ('an', 'U2 U4 V4 W4'),
    ])
      for (final (index, pin) in pins.split(' ').indexed)
        pin: '$signal[$index]',
  };

  static String _wrapper(
    String top,
    Map<String, String> pins, {
    bool externalClock = false,
    bool instruments = false,
  }) {
    final ports = <String, Map<int, String>>{};
    final scalars = <String>{};
    for (final entry in pins.entries) {
      final port = entry.value.split('[').first;
      final indexed = entry.value.contains('[');
      if (!indexed) scalars.add(port);
      final index = indexed
          ? int.parse(entry.value.split('[').last.split(']').first)
          : 0;
      if (index > 255)
        throw FormatException(
          'Índice de puerto fuera de rango: ${entry.value}.',
        );
      final bits = ports.putIfAbsent(port, () => {});
      if (bits.containsKey(index))
        throw FormatException('Asignación duplicada: ${entry.value}.');
      bits[index] = entry.key;
    }
    final declarations = StringBuffer();
    final connections = <String>[];
    for (final entry in ports.entries) {
      final isInput =
          entry.value.values.first == 'clk' ||
          entry.value.values.first.startsWith('sw[') ||
          entry.value.values.first.startsWith('buttons[');
      if (entry.value.values.any(
        (signal) =>
            (signal == 'clk' ||
                signal.startsWith('sw[') ||
                signal.startsWith('buttons[')) !=
            isInput,
      )) {
        throw FormatException(
          'El puerto ${entry.key} mezcla entradas y salidas.',
        );
      }
      final max = entry.value.keys.reduce((a, b) => a > b ? a : b);
      final expressions = <String>[];
      for (var i = max; i >= 0; i--) {
        var value = entry.value[i];
        if (value == null) {
          value = isInput ? "1'b0" : 'unused_${connections.length}_$i';
          if (!isInput) declarations.writeln('wire $value;');
        }
        expressions.add(value);
      }
      final value = scalars.contains(entry.key)
          ? expressions.single
          : '{${expressions.join(', ')}}';
      connections.add('.${entry.key}($value)');
    }
    for (final signal in _boardPins.values.where(
      (signal) =>
          signal != 'clk' &&
          !signal.startsWith('sw[') &&
          !signal.startsWith('buttons['),
    )) {
      if (!pins.containsKey(signal)) {
        declarations.writeln(
          "assign $signal = 1'b${signal.startsWith('led[') ? 0 : 1};",
        );
      }
    }
    if (instruments) {
      for (final signal in [
        for (var i = 0; i < 32; i++) 'probe[$i]',
        ..._vgaPins.values.map(_vgaSignal),
      ]) {
        if (!pins.containsKey(signal))
          declarations.writeln("assign $signal = 1'b0;");
      }
    }
    final declaration = externalClock
        ? instruments
              ? externalPorts.replaceFirst(
                  'output wire [3:0] an',
                  '''output wire [3:0] an,
  output wire [31:0] probe,
  output wire [3:0] vga_red, vga_green, vga_blue,
  output wire vga_hsync, vga_vsync''',
                )
              : externalPorts
        : '''
module arclab_poc;
  reg clk = 0;
  always #5 clk = ~clk;
  reg [15:0] sw = 0;
  reg [4:0] buttons = 0;
  wire [15:0] led;
  wire [6:0] seg;
  wire [3:0] an;
  wire dp;''';
    return '''
`timescale 1ns/1ps
$declaration
  $declarations
  $top dut(${connections.join(', ')});
endmodule
''';
  }

  static const externalPorts = '''
module arclab_poc(
  input wire clk,
  input wire [15:0] sw,
  input wire [4:0] buttons,
  output wire [15:0] led,
  output wire [6:0] seg,
  output wire [3:0] an
);
  wire dp;''';
}
