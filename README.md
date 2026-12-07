# Sirius

<img src="assets/sirius.png" alt="Sirius, perro blanco y negro con una pelota de tenis" width="220" align="right">

**Sirius** es un motor de simulación digital para Artix 7 que forma parte de ArcLab Studio. Lleva el nombre del perro que aparece en esta portada y en la animación de carga de ArcLab.

Sirve para probar circuitos combinacionales, contadores y máquinas de estado, observar LEDs y displays de siete segmentos, y experimentar con VGA, PMOD, pulsos digitales y un DAC virtual ideal.

<br clear="right">

La versión **0.2.0** detecta MSYS2 mediante GCC UCRT64. Verilator solo se usa en el benchmark comparativo opcional.

## Arquitectura

```mermaid
flowchart LR
  X["XPR, RTL y XDC"] --> D["Adaptador Dart"]
  D --> Y["Yosys y Slang"]
  Y --> J["Red de operaciones sobre buses"]
  J --> C["Generador Dart → board.c"]
  C --> G["GCC → modelo ejecutable"]
  G <-->|"Estímulos y muestras por lotes"| A["ArcLab · Basys 3"]
  N["Red de señales"] --> R["Intérprete independiente en Rust"]
```

1. El adaptador Dart lee el XPR como XML, localiza el RTL y asocia nombres de señales a pines físicos usando el XDC.
2. Yosys y Slang elaboran el diseño, resuelven su jerarquía y generan una red que conserva operaciones sobre buses como sumas y comparaciones.
3. El generador Dart ordena las dependencias combinacionales y produce un archivo C para el circuito. El código conserva los anchos de buses y actualiza juntos los registros de cada flanco.
4. GCC compila el modelo. ArcLab alimenta switches y pulsadores por lotes. El ejecutable devuelve LEDs, display y valores PMOD, además de cuadros VGA cuando se activa la captura.

## Por qué Rust y por qué C

**Rust** se eligió para el intérprete de referencia. Sus tipos permiten representar cada operación de forma explícita, validar la red antes de simular y reutilizar los búferes del estado. El núcleo se prueba de forma independiente con Cargo. [Código Rust](src/lib.rs) · [Pruebas](tests/simulation.rs)

**C** es el lenguaje de salida del backend que usa ArcLab para los XPR. Emitir una suma de bus como una operación nativa con su máscara de ancho le permite a GCC optimizar el circuito concreto. El C generado también se puede inspeccionar y compilar aparte. El generador actual está escrito en **Dart** y su ruta de ejecución no requiere Rust ni Cargo. [Generador](lib/sirius_c.dart) · [Adaptador](lib/sirius_session.dart)

En una prueba de LAB4 en Windows, el backend C alcanzó **29,88 millones de ciclos/s** y Verilator **14,24 millones** en la misma ejecución. LEDs y display coincidieron en ocho muestras. En una ejecución anterior del mismo caso, el intérprete Rust alcanzó **0,148 millones de ciclos/s**. Son resultados de consola para ese diseño y equipo.

## Pruebas y ejemplo

Con Rust y Cargo instalados:

```powershell
cargo test --locked
cargo test --release --locked
```

Para el backend C en Windows, instala Dart, OSS CAD Suite con Yosys y Slang, y MSYS2 UCRT64 con GCC. Sirius busca `ucrt64/bin/gcc.exe` bajo `ARCLAB_MSYS2_ROOT` y en las rutas habituales de MSYS2. Las pruebas de flancos y VGA usan la misma detección.

```powershell
$env:ARCLAB_OSS_CAD_ROOT = 'C:/oss-cad-suite'
$env:ARCLAB_MSYS2_ROOT = 'C:/msys64'
dart pub get
dart run tool/sirius_edges_smoke.dart
dart run tool/sirius_vga_smoke.dart examples/basys3_vga_square/VGA_Cuadrado.xpr
```

El [ejemplo VGA](examples/basys3_vga_square) trae el XPR, RTL, XDC y un Tcl para recrear el proyecto en Vivado. En ArcLab, selecciona **Sirius**, abre **Monitor VGA** y usa los pulsadores de dirección para mover un cuadrado. BTNC lo centra. Puedes leer y simular este XPR con Sirius sin instalar Vivado.

Para comparar Sirius con Verilator en LAB4, instala también Verilator y G++ UCRT64 y pasa la ruta al XPR de ese proyecto:

```powershell
dart run tool/sirius_benchmark.dart "C:/ruta/al/LAB4_Basys3.xpr"
```

## Alcance

El backend C admite un subconjunto de RTL sintetizable de dos estados, buses de hasta 64 bits y ambos flancos del reloj de la placa. El monitor usa un perfil VGA de 640 × 480. Los modelos propietarios de Vivado, los relojes derivados y la simulación analógica de componentes físicos quedan pendientes.

[ArcLab Studio](https://thenicolen.github.io/ArcLab/)
