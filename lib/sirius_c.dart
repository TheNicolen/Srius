import 'dart:collection';

/// Emits an executable board model from the flattened Yosys word-level IR.
String generateSiriusC(Map<String, dynamic> netlist) {
  final top = netlist['modules']['arclab_poc'] as Map<String, dynamic>;
  final ports = top['ports'] as Map<String, dynamic>;
  List<Object> port(String name) =>
      (ports[name]['bits'] as List).cast<Object>();
  final clock = port('clk').single;
  final definitions = <Object, (int, int)>{};
  final cells = (top['cells'] as Map<String, dynamic>).values
      .cast<Map<String, dynamic>>()
      .toList();
  final initialized = <Object, int>{};
  for (final net in (top['netnames'] as Map<String, dynamic>).values) {
    final init = net['attributes']['init'] as String?;
    if (init == null) continue;
    for (final (index, bit) in (net['bits'] as List).indexed) {
      final value = int.tryParse(init[init.length - index - 1]);
      if (bit is int && value != null) {
        if (initialized.putIfAbsent(bit, () => value) != value) {
          throw const FormatException('Inicialización contradictoria.');
        }
      }
    }
  }

  void define(int id, List<Object> bits) {
    if (bits.isEmpty || bits.length > 64) {
      throw const FormatException('Sirius admite buses de 1 a 64 bits.');
    }
    for (final (offset, bit) in bits.indexed) {
      if (bit is! int || definitions.containsKey(bit)) {
        throw FormatException(
          'Controladores incompatibles para la señal $bit.',
        );
      }
      definitions[bit] = (id, offset);
    }
  }

  List<Object> pins(Map<String, dynamic> cell, String name) =>
      (cell['connections'][name] as List).cast<Object>();
  define(-1, port('sw'));
  define(-2, port('buttons'));
  define(-3, [clock]);
  final registers = <int, List<Object>>{};
  final falling = <int>{};
  for (final (id, cell) in cells.indexed) {
    final type = cell['type'];
    if (type == r'$dff') {
      final params = cell['parameters'] as Map;
      if (pins(cell, 'CLK').single != clock) {
        throw const FormatException(
          'Sirius requiere el reloj clk de la placa.',
        );
      }
      if (int.parse(params['CLK_POLARITY'] as String, radix: 2) == 0) {
        falling.add(id);
      }
      registers[id] = pins(cell, 'Q');
    }
    if (!(cell['connections'] as Map).containsKey(
      type == r'$dff' ? 'Q' : 'Y',
    )) {
      throw FormatException('Celda RTL no compatible con Sirius: $type.');
    }
    define(id, pins(cell, type == r'$dff' ? 'Q' : 'Y'));
  }

  String mask(int width) =>
      width == 64 ? 'UINT64_MAX' : '((UINT64_C(1) << $width) - 1)';
  String valueName(int id) => switch (id) {
    -1 => 'sw',
    -2 => 'buttons',
    -3 => 'clock',
    _ => registers.containsKey(id) ? 'reg_$id' : 'v$id',
  };
  (int, int)? source(Object bit) {
    if (bit == '0' || bit == '1' || bit == 'x') return null;
    return definitions[bit] ??
        (throw FormatException('Señal sin controlador compatible: $bit.'));
  }

  var readsClock = false;
  String bus(List<Object> bits, {bool signed = false}) {
    if (bits.isEmpty || bits.length > 64) {
      throw const FormatException('Operando fuera del rango de 1 a 64 bits.');
    }
    final pieces = <String>[];
    for (var i = 0; i < bits.length;) {
      final first = source(bits[i]);
      final start = i++;
      if (first == null) {
        if (bits[start] == '1') pieces.add('(UINT64_C(1) << $start)');
        continue;
      }
      final (id, offset) = first;
      if (id == -3) readsClock = true;
      while (i < bits.length && source(bits[i]) == (id, offset + i - start)) {
        i++;
      }
      final part = '((${valueName(id)} >> $offset) & ${mask(i - start)})';
      pieces.add(start == 0 ? part : '($part << $start)');
    }
    final raw = pieces.isEmpty ? 'UINT64_C(0)' : '(${pieces.join(' | ')})';
    if (!signed || bits.length == 64) return raw;
    final sign = '(UINT64_C(1) << ${bits.length - 1})';
    return '(($raw ^ $sign) - $sign)';
  }

  final users = List.generate(cells.length, (_) => <int>[]);
  final indegree = List<int>.filled(cells.length, 0);
  for (final (id, cell) in cells.indexed) {
    if (registers.containsKey(id)) continue;
    final inputs = (cell['connections'] as Map).entries.where(
      (p) => p.key != 'Y',
    );
    final deps = <int>{};
    for (final pin in inputs) {
      for (final Object bit in pin.value as List) {
        final origin = source(bit);
        if (origin != null &&
            origin.$1 >= 0 &&
            !registers.containsKey(origin.$1)) {
          deps.add(origin.$1);
        }
      }
    }
    indegree[id] = deps.length;
    for (final dep in deps) {
      users[dep].add(id);
    }
  }
  final ready = Queue<int>.of([
    for (final id in List.generate(cells.length, (i) => i))
      if (!registers.containsKey(id) && indegree[id] == 0) id,
  ]);

  final out = StringBuffer(_includes);
  for (final entry in registers.entries) {
    var init = BigInt.zero;
    for (final (offset, bit) in entry.value.indexed) {
      if (initialized[bit] == 1) init |= BigInt.one << offset;
    }
    out.writeln(
      'static uint64_t reg_${entry.key} = UINT64_C($init), next_${entry.key};',
    );
  }
  out.writeln('static unsigned led, seg, an, probe, vga;');
  out.writeln(
    'static inline void settle(uint64_t sw, uint64_t buttons, uint64_t clock) {',
  );
  var visited = 0;
  while (ready.isNotEmpty) {
    final id = ready.removeFirst();
    visited++;
    final cell = cells[id];
    final type = cell['type'] as String;
    final width = pins(cell, 'Y').length;
    final params = cell['parameters'] as Map;
    bool isSigned(String name) =>
        int.tryParse(params['${name}_SIGNED'] as String? ?? '0', radix: 2) == 1;
    String read(String name, {bool signed = false}) =>
        bus(pins(cell, name), signed: signed);
    final signedPair = isSigned('A') && isSigned('B');
    String binary(String op) =>
        '(${read('A', signed: signedPair)} $op ${read('B', signed: signedPair)})';
    String compare(String op) {
      // Flipping the sign bit turns two's-complement order into unsigned order.
      final sign = signedPair ? ' ^ (UINT64_C(1) << 63)' : '';
      return '((${read('A', signed: signedPair)}$sign) $op '
          '(${read('B', signed: signedPair)}$sign))';
    }

    String shift() {
      final aWidth = pins(cell, 'A').length;
      final contextWidth = aWidth > width ? aWidth : width;
      final a = read('A', signed: isSigned('A'));
      final b = read('B');
      return switch (type) {
        r'$shl' || r'$sshl' => 'shift_left($a, $b)',
        r'$shr' => 'shift_right($a & ${mask(contextWidth)}, $b)',
        r'$sshr' =>
          isSigned('A') ? 'shift_arithmetic($a, $b)' : 'shift_right($a, $b)',
        r'$shift' || r'$shiftx' => () {
          final value = type == r'$shiftx'
              ? read('A')
              : '($a & ${mask(contextWidth)})';
          final offset = read('B', signed: isSigned('B'));
          return isSigned('B')
              ? 'shift_index($value, $offset)'
              : 'shift_right($value, $offset)';
        }(),
        _ => throw StateError('Desplazamiento no reconocido.'),
      };
    }

    String priorityMux() {
      final select = pins(cell, 'S');
      final data = pins(cell, 'B');
      if (data.length != width * select.length) {
        throw const FormatException('Multiplexor de ancho inválido.');
      }
      var branch = read('A');
      for (final (i, bit) in select.indexed) {
        branch =
            '(${bus([bit])} ? ${bus(data.sublist(i * width, (i + 1) * width))} : $branch)';
      }
      return branch;
    }

    final expression = switch (type) {
      r'$mux' => '(${read('S')} ? ${read('B')} : ${read('A')})',
      r'$pmux' => priorityMux(),
      r'$add' => binary('+'),
      r'$sub' => binary('-'),
      r'$mul' => binary('*'),
      r'$eq' => binary('=='),
      r'$ne' => binary('!='),
      r'$lt' => compare('<'),
      r'$le' => compare('<='),
      r'$gt' => compare('>'),
      r'$ge' => compare('>='),
      r'$shl' ||
      r'$shr' ||
      r'$sshl' ||
      r'$sshr' ||
      r'$shift' ||
      r'$shiftx' => shift(),
      r'$or' => binary('|'),
      r'$and' => binary('&'),
      r'$xor' => binary('^'),
      r'$not' => '~${read('A')}',
      r'$logic_not' => '!${read('A')}',
      r'$logic_or' => binary('||'),
      r'$logic_and' => binary('&&'),
      r'$reduce_or' || r'$reduce_bool' => '(${read('A')} != 0)',
      r'$reduce_and' =>
        '(${bus(pins(cell, 'A'))} == ${mask(pins(cell, 'A').length)})',
      _ => throw FormatException('Celda RTL no compatible con Sirius: $type.'),
    };
    out.writeln('    const uint64_t v$id = $expression & ${mask(width)};');
    for (final user in users[id]) {
      if (--indegree[user] == 0) ready.add(user);
    }
  }
  if (visited + registers.length != cells.length) {
    throw const FormatException('El RTL contiene un ciclo combinacional.');
  }
  for (final signal in ['led', 'seg', 'an']) {
    out.writeln('    $signal = (unsigned)${bus(port(signal))};');
  }
  out.writeln('    probe = (unsigned)${bus(port('probe'))};');
  out.writeln(
    '    vga = (unsigned)${bus([...port('vga_red'), ...port('vga_green'), ...port('vga_blue'), ...port('vga_hsync'), ...port('vga_vsync')])};',
  );
  for (final id in registers.keys) {
    out.writeln('    next_$id = ${bus(pins(cells[id], 'D'))};');
  }
  out.writeln('}');
  out.writeln('static inline void tick(uint64_t sw, uint64_t buttons) {');
  if (readsClock) out.writeln('    settle(sw, buttons, 1);');
  for (final id in registers.keys.where((id) => !falling.contains(id))) {
    out.writeln('    reg_$id = next_$id;');
  }
  if (falling.isNotEmpty && !readsClock) {
    out.writeln('    settle(sw, buttons, 1);');
  }
  if (readsClock) out.writeln('    settle(sw, buttons, 0);');
  for (final id in falling) {
    out.writeln('    reg_$id = next_$id;');
  }
  out.writeln('    settle(sw, buttons, 0);\n}');
  out.write(_runner);
  return out.toString();
}

const _includes = r'''
#include <inttypes.h>
#include <stdio.h>
#include <string.h>
#include <windows.h>

static inline uint64_t shift_left(uint64_t a, uint64_t b) {
    return b < 64 ? a << b : 0;
}
static inline uint64_t shift_right(uint64_t a, uint64_t b) {
    return b < 64 ? a >> b : 0;
}
static inline uint64_t shift_arithmetic(uint64_t a, uint64_t b) {
    const uint64_t fill = 0 - (a >> 63);
    return shift_right(a ^ fill, b) ^ fill;
}
static inline uint64_t shift_index(uint64_t a, uint64_t b) {
    return b >> 63 ? shift_left(a, 0 - b) : shift_right(a, b);
}
''';

const _runner = r'''
// VGA 640x480: negative sync, 25 MHz pixels sampled with a 100 MHz board clock.
enum { VGA_WIDTH = 640, VGA_HEIGHT = 480, VGA_CHARS = VGA_WIDTH * VGA_HEIGHT * 2 };
static char drawing[VGA_CHARS], complete[VGA_CHARS];
static unsigned h_previous = 1, v_previous = 1;
static unsigned since_h, lines;
static int h_locked, v_locked, frame_ready, capturing;

static void vga_tick(unsigned pins) {
    const unsigned h = (pins >> 12) & 1, v = (pins >> 13) & 1;
    if (v && !v_previous) {
        v_locked = 1;
        lines = 0;
    }
    if (h && !h_previous) {
        h_locked = 1;
        since_h = 0;
        if (v_locked && lines < 600) ++lines;
    } else if (since_h < 4000) {
        ++since_h;
    }
    h_previous = h;
    v_previous = v;
    // After each HSYNC pulse, wait 48 pixels. VSYNC has a 33-line back porch.
    if (!h_locked || !v_locked || lines < 33 || lines >= 513 ||
        since_h < 192 || since_h >= 2752 || since_h % 4 != 2) return;
    const unsigned x = (since_h - 192) / 4;
    const unsigned y = lines - 33;
    static const char alphabet[] =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    const unsigned i = (y * VGA_WIDTH + x) * 2;
    drawing[i] = alphabet[(pins >> 6) & 63];
    drawing[i + 1] = alphabet[pins & 63];
    if (x == VGA_WIDTH - 1 && y == VGA_HEIGHT - 1) {
        memcpy(complete, drawing, VGA_CHARS);
        frame_ready = 1;
        v_locked = 0;
    }
}

int main(void) {
    LARGE_INTEGER frequency, start, end;
    if (!QueryPerformanceFrequency(&frequency)) return 1;
    uint64_t cycle = 0, last_seen[4] = {0};
    unsigned digits[4] = {127, 127, 127, 127};
    unsigned previous_an = 16, previous_seg = 128;
    unsigned sw, buttons, count, capture, wave_bit, period, high;
    while (scanf("%u %u %u %u %u %u %u",
                 &sw, &buttons, &count, &capture, &wave_bit, &period, &high) == 7) {
        if (wave_bit > 15 || (period && (high == 0 || high >= period))) return 1;
        if (!capture || !capturing) {
            h_previous = v_previous = 1;
            h_locked = v_locked = 0;
            since_h = lines = 0;
            if (capture) memset(drawing, 'A', VGA_CHARS);
        }
        capturing = capture != 0;
        frame_ready = 0;
        QueryPerformanceCounter(&start);
        const unsigned mask = 1u << wave_bit;
        unsigned phase = period ? (unsigned)(cycle % period) : 0;
        unsigned applied_sw = period ? ((sw & ~mask) | (phase < high ? mask : 0)) : sw;
        settle(applied_sw, buttons, 0);
        for (unsigned i = 0; i < count; ++i) {
            if (period) {
                const unsigned next_sw = (sw & ~mask) | (phase < high ? mask : 0);
                if (next_sw != applied_sw) {
                    applied_sw = next_sw;
                    settle(applied_sw, buttons, 0);
                }
                if (++phase == period) phase = 0;
            }
            tick(applied_sw, buttons);
            ++cycle;
            if (capturing) vga_tick(vga);
            if (i % 64 == 0 || an != previous_an || seg != previous_seg) {
                previous_an = an;
                previous_seg = seg;
                for (unsigned j = 0; j < 4; ++j) {
                    if (!(an & (1u << j))) {
                        digits[j] = seg;
                        last_seen[j] = cycle;
                    }
                }
            }
        }
        for (unsigned j = 0; j < 4; ++j) {
            if (cycle - last_seen[j] > 1000000) digits[j] = 127;
        }
        QueryPerformanceCounter(&end);
        const uint64_t us = (uint64_t)(end.QuadPart - start.QuadPart) *
                            1000000u / (uint64_t)frequency.QuadPart;
        printf("%" PRIu64 "|%u|%u,%u,%u,%u|%" PRIu64 "|%u|%u|",
               cycle, led, digits[0], digits[1], digits[2], digits[3], us, probe, vga);
        if (frame_ready) fwrite(complete, 1, VGA_CHARS, stdout);
        printf("|%u\n", applied_sw);
        fflush(stdout);
    }
    return 0;
}
''';
