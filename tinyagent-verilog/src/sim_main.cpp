#include "Vtinyagent_top.h"
#include "verilated.h"
#include <cstdlib>

extern "C" void dpi_set_args(int argc, char **argv);
extern "C" void dpi_term_restore_exact(void);

int main(int argc, char **argv) {
    dpi_set_args(argc, argv);

    Vtinyagent_top *top = new Vtinyagent_top;
    top->clk = 0;
    top->eval();

    while (!top->done && !Verilated::gotFinish()) {
        top->clk = 1;
        top->eval();
        top->clk = 0;
        top->eval();
    }

    int code = top->exit_code;
    delete top;
    dpi_term_restore_exact();
    return code;
}
