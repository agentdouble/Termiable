#include "NativeChromium.h"
#include <cstring>
int main(int argc, char **argv) {
    if (argc == 2 && std::strcmp(argv[1], "--check-bridge") == 0) return mc_compiled() ? 0 : 1;
    return mc_helper_main(argc, argv);
}
