#!/bin/sh
# smoke-avr-gcc.sh — 配布物の avr-gcc で小さなプログラムをビルドし、hex を出力する。
# Android の /system/bin/sh でも動くよう POSIX sh だけで書く。
#
# 使い方: smoke-avr-gcc.sh <prefix-dir> <output-dir>
set -eu
B=$1/bin
O=$2
mkdir -p "$O"
cd "$O"

cat > a.c <<'EOF'
#include <avr/io.h>
#include <avr/interrupt.h>
volatile unsigned char n;
float scale(float x);
ISR(RTC_CNT_vect) { RTC.INTFLAGS = RTC_OVF_bm; n++; }
int main(void) { PORTA.DIRSET = PIN7_bm; sei(); for (;;) PORTA.OUT = (unsigned char)scale(n); }
EOF
cat > b.cpp <<'EOF'
#include <math.h>
template <typename T> static T twice(T v) { return v + v; }
extern "C" float scale(float x) { return twice(sqrtf(x)); }
EOF

"$B/avr-gcc" --version
for mcu in avr64du32 avr32du20; do
  for lto in "" "-flto -fno-fat-lto-objects"; do
    name=$mcu${lto:+-lto}
    "$B/avr-gcc" -mmcu=$mcu -Os $lto -c a.c -o a.o
    "$B/avr-g++" -mmcu=$mcu -Os $lto -c b.cpp -o b.o
    "$B/avr-gcc-ar" rcs libb.a b.o
    "$B/avr-gcc" -mmcu=$mcu -Os $lto -fuse-linker-plugin a.o libb.a -lm -o "$name.elf"
    "$B/avr-objcopy" -O ihex "$name.elf" "$name.hex"
    "$B/avr-size" "$name.elf"
    rm -f a.o b.o libb.a
  done
done
