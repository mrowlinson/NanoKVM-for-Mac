# nanoCRC32 golden vectors (bundle 2 gate)

Scalar `nanoCRC32` in NanoKVMDriver.cpp is CRC-32/ISO-HDLC
(poly 0xEDB88320 reflected, init 0xFFFFFFFF, xorout 0xFFFFFFFF).
Vectors captured 2026-12-14 from the shipping scalar implementation
(extracted verbatim, clang++ -O2) and cross-checked against
Python `binascii.crc32` — identical on all inputs.

| input | CRC32 |
|---|---|
| empty | 0x00000000 |
| "123456789" | 0xCBF43926 |
| pattern len=1 | 0x4C667A2E |
| pattern len=1000 | 0x8902161E |
| pattern len=65536 | 0x7BEEC92A |
| pattern len=1048576 | 0xD424BDC1 |
| "a" x 1000 | 0x9A38DA03 |

pattern[i] = (i*31 + 7) & 0xFF.

NEON replacement must reproduce these exactly (full-buffer CRC,
same init/final xor). Note: helper-side dedup uses ARM CRC32
instruction strided hash (frame_crc32_strided) — different
algorithm, not interchangeable with this vector set.

## CPU measurement method (baseline for bundle-2 comparison)

Script: main-repo tmp/cpu-measure.py — posts synthetic mouse moves
in a circle for 8s (CGEvent), samples dext+app CPU (top/ps) and
dext counters (GetStatus) before/after. Baseline (v4, pre-throttle
fix era measurements superseded): nanoCRC32 ≈ 19% of one core.
at ~31 fps unique frames during scripted motion; app mostly idle.
Sustained-60fps-unique estimate ~38% is extrapolated, not measured.
Owner's >70% observation was v3 (pre publish-throttle). Re-measure
scalar baseline with this script immediately before NEON lands so
the comparison is like-for-like.
