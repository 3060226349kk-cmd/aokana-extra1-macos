// smolv_decode <in.smolv> <out.spv> : SMOL-V -> SPIR-V (Unity stores Vulkan shader stages as SMOL-V)
#include "smolv.h"
#include <cstdio>
#include <vector>

int main(int argc, char **argv) {
    if (argc != 3) { fprintf(stderr, "usage: smolv_decode in out\n"); return 2; }
    FILE *f = fopen(argv[1], "rb"); if (!f) return 1;
    std::vector<unsigned char> in; unsigned char buf[65536]; size_t n;
    while ((n = fread(buf, 1, sizeof buf, f)) > 0) in.insert(in.end(), buf, buf + n);
    fclose(f);
    size_t outSize = smolv::GetDecodedBufferSize(in.data(), in.size());
    if (!outSize) { fprintf(stderr, "not smol-v\n"); return 1; }
    std::vector<unsigned char> out(outSize);
    if (!smolv::Decode(in.data(), in.size(), out.data(), outSize)) { fprintf(stderr, "decode failed\n"); return 1; }
    f = fopen(argv[2], "wb"); fwrite(out.data(), 1, out.size(), f); fclose(f);
    return 0;
}
