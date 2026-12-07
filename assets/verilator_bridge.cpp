#include "Varclab_poc.h"
#include "verilated.h"

#include <array>
#include <chrono>
#include <cstdint>
#include <iostream>

int main() {
    VerilatedContext context;
    Varclab_poc model{&context};
    std::array<int, 4> digits{127, 127, 127, 127};
    std::array<std::uint64_t, 4> last_seen{};
    std::uint64_t cycle = 0;
    unsigned switches, buttons, count;
    unsigned previous_an = 16, previous_seg = 128;
    model.clk = 0;
    while (std::cin >> switches >> buttons >> count) {
        const auto started = std::chrono::steady_clock::now();
        model.sw = switches;
        model.buttons = buttons;
        model.eval();
        for (unsigned i = 0; i < count; ++i) {
            context.timeInc(5000);
            model.clk = 1;
            model.eval();
            context.timeInc(5000);
            model.clk = 0;
            model.eval();
            ++cycle;
            if (i == 0 || model.an != previous_an || model.seg != previous_seg || i % 64 == 0) {
                previous_an = model.an;
                previous_seg = model.seg;
                for (unsigned digit = 0; digit < 4; ++digit) {
                    if ((model.an & (1u << digit)) == 0) {
                        digits[digit] = model.seg;
                        last_seen[digit] = cycle;
                    }
                }
            }
        }
        for (unsigned digit = 0; digit < 4; ++digit) {
            if (cycle - last_seen[digit] > 1000000) digits[digit] = 127;
        }
        const auto elapsed = std::chrono::duration_cast<std::chrono::microseconds>(
            std::chrono::steady_clock::now() - started).count();
        std::cout << cycle << '|' << unsigned(model.led) << '|'
                  << digits[0] << ',' << digits[1] << ',' << digits[2] << ','
                  << digits[3] << '|' << elapsed << std::endl;
    }
    model.final();
}
