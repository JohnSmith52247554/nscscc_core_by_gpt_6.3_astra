#!/usr/bin/env python3
"""Check every element of the eight native app outputs against Python oracles."""

import csv
import io
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[2]
APPS = ROOT / "tb/compare/apps"


def samples(n):
    seed = 1
    for _ in range(n):
        seed = (1664525 * seed + 1013904223) % (1 << 32)
        yield seed >> 24


def fir():
    # Two sliding sums have the same triangular impulse response as the FIR.
    signal = [x - 128 for x in samples(1044)]
    boxes = [sum(signal[i:i + 11]) for i in range(1034)]
    return [sum(boxes[i:i + 11]) for i in range(1024)]


def packbits():
    data = bytes(x if i % 32 <= (i // 32) % 25 else i // 32
                 for i, x in enumerate(samples(4096)))
    encoded = bytearray()
    start = 0

    def literals(end):
        for k in range(start, end, 128):
            block = data[k:min(k + 128, end)]
            encoded.append(len(block) - 1)
            encoded.extend(block)

    for run in re.finditer(rb"(.)\1{2,127}", data, re.S):
        literals(run.start())
        encoded.extend([257 - len(run.group()), run.group()[0]])
        start = run.end()
    literals(len(data))
    return list(encoded + data)


def matmul():
    values = (x - 128 for x in samples(2 * 24**2))
    a, b = ([[next(values) for _ in range(24)] for _ in range(24)] for _ in range(2))
    return [sum(x * y for x, y in zip(row, col)) for row in a for col in zip(*b)]


def csvparse():
    block = '7,"a,b",0,z\n1,"say ""hi""",,stop\nx,y,"line\nbreak",9\n",",u,v,""\n'
    records = csv.reader(io.StringIO(block * 96))
    return [ord(c) for row in records for field in row for c in field + "\0"]


def sobel():
    pixels = list(samples(64**2))

    def gradient(i, across, along):
        return sum(weight * (pixels[i + d + across] - pixels[i + d - across])
                   for d, weight in zip((-along, 0, along), (1, 2, 1)))

    return [abs(gradient(i, 1, 64)) + abs(gradient(i, 64, 1))
            for i in range(64**2) if 1 <= i // 64 <= 62 and 1 <= i % 64 <= 62]


def shortest():
    # Bellman-Ford provides a check independent of the heap and Dijkstra code.
    values = samples(256 * 7)
    edges = []
    for u in range(256):
        edges.append((u, (u + 1) % 256, next(values) + 1))
        for _ in range(3):
            edges.append((u, next(values), next(values) + 1))
    distances = [0] + [2**32 - 1] * 255
    for _ in range(255):
        old = distances.copy()
        for u, v, w in edges:
            distances[v] = min(distances[v], old[u] + w)
        if old == distances:
            break
    return distances


def kmp():
    text = "".join("A" if x < 128 else "C" for x in samples(8192))
    return [i for i in range(len(text)) if text.startswith("ACACACA", i)]


def mandelbrot():
    def dwell(x, y):
        a = b = steps = 0
        while steps < 16 and a*a + b*b <= 4 * 4096**2:
            a, b = (a*a - b*b) // 4096 + x, (2*a*b) // 4096 + y
            steps += 1
        return steps

    return [dwell(-8192 + 256*x, -4096 + 256*y) for y in range(32) for x in range(48)]


# Include the application source to read its internal arrays after the self-test.
CASES = [
    (fir, "N", "output[i]"),
    (packbits, "result + N", "i < result ? coded[i] : restored[i-result]"),
    (matmul, "N*N", "c[i/N][i%N]"),
    (csvparse, "used", "decoded[i]"),
    (sobel, "OUT", "magnitude[i]"),
    (shortest, "N", "distance[i]"),
    (kmp, "result", "matches[i]"),
    (mandelbrot, "WIDTH*HEIGHT", "image[i/WIDTH][i%WIDTH]"),
]


def main():
    base = ROOT / "build/compare/appcheck"
    base.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=base) as tmp:
        binary = Path(tmp) / "host"
        for oracle, length, expr in CASES:
            name = oracle.__name__
            expected = oracle()
            source = f'''
#include <stdio.h>
#include "{name}.c"
int main(void) {{
    prepare();
    int result = run_bench();
    if (!verify(result) || verify(result+1)) return 1;
    for (int i = 0; i < {length}; ++i)
        printf("%d\\n", (int)({expr}));
    return 0;
}}
'''
            for opt in ("-O2", "-O3", "-Os"):
                subprocess.run(["gcc", "-std=c11", opt, "-ffreestanding", "-fno-builtin",
                                "-fsanitize=undefined", "-fno-sanitize-recover=all",
                                "-I", APPS, "-x", "c", "-", "-o", binary],
                               input=source, text=True, check=True)
                actual = list(map(int, subprocess.check_output([binary]).split()))
                if actual != expected:
                    raise ValueError(f"Output mismatch in {name} {opt}")
            print(f"{name}  {len(expected)} elements  -O2 -O3 -Os PASS")


if __name__ == "__main__":
    main()
