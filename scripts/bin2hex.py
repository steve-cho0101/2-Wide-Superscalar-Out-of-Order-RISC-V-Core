#!/usr/bin/env python3
"""Convert a raw binary (objcopy -O binary) into a $readmemh file:
one little-endian 32-bit word per line, starting at address 0."""

import sys


def main() -> None:
    if len(sys.argv) != 3:
        sys.exit("usage: bin2hex.py <in.bin> <out.hex>")
    data = open(sys.argv[1], "rb").read()
    data += b"\x00" * (-len(data) % 4)
    with open(sys.argv[2], "w") as out:
        for i in range(0, len(data), 4):
            out.write(f"{int.from_bytes(data[i:i + 4], 'little'):08x}\n")


if __name__ == "__main__":
    main()
