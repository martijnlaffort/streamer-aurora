#!/usr/bin/env python3
"""Writes a small PGS (.sup) subtitle file: white blocks on a dark plate.

Blu-ray style subtitles are pictures, not text, and ffmpeg cannot make them
from an .srt. The device check needs a film that carries one, to prove that
picture subtitles are drawn at all. The "text" is five blocks and a bar: a
shape no text renderer would ever produce by accident.
"""
import struct
import sys

W, H = 1280, 720      # video size
OW, OH = 480, 90      # subtitle picture
OX, OY = (W - OW) // 2, 560
CLOCK = 90000


def segment(pts, kind, body):
    return b'PG' + struct.pack('>IIBH', int(pts * CLOCK), 0, kind, len(body)) + body


def rle(rows):
    out = bytearray()
    for row in rows:
        i = 0
        while i < len(row):
            colour = row[i]
            run = 1
            while i + run < len(row) and row[i + run] == colour and run < 16383:
                run += 1
            if colour == 0:
                out += bytes([0, run]) if run < 64 else bytes([0, 0x40 | run >> 8, run & 255])
            elif run < 3:
                out += bytes([colour] * run)
            elif run < 64:
                out += bytes([0, 0x80 | run, colour])
            else:
                out += bytes([0, 0xC0 | run >> 8, run & 255, colour])
            i += run
        out += b'\x00\x00'
    return bytes(out)


def picture():
    rows = []
    for y in range(OH):
        row = [1] * OW
        for block in range(5):
            x0 = 30 + block * 88
            if 14 <= y < 56:
                row[x0:x0 + 60] = [2] * 60
        if 66 <= y < 76:
            row[30:OW - 30] = [2] * (OW - 60)
        rows.append(row)
    return rows


def show(pts, number):
    pcs = struct.pack('>HHBHBBBB', W, H, 0x10, number, 0x80, 0, 0, 1)
    pcs += struct.pack('>HBBHH', 0, 0, 0, OX, OY)
    wds = bytes([1, 0]) + struct.pack('>HHHH', OX, OY, OW, OH)
    pds = bytes([0, 0]) + bytes([1, 30, 128, 128, 220]) + bytes([2, 235, 128, 128, 255])
    data = rle(picture())
    ods = struct.pack('>HBB', 0, 0, 0xC0) + (len(data) + 4).to_bytes(3, 'big')
    ods += struct.pack('>HH', OW, OH) + data
    return b''.join(segment(pts, k, b) for k, b in
                    ((0x16, pcs), (0x17, wds), (0x14, pds), (0x15, ods), (0x80, b'')))


def clear(pts, number):
    pcs = struct.pack('>HHBHBBBB', W, H, 0x10, number, 0x00, 0, 0, 0)
    wds = bytes([1, 0]) + struct.pack('>HHHH', OX, OY, OW, OH)
    return b''.join(segment(pts, k, b) for k, b in ((0x16, pcs), (0x17, wds), (0x80, b'')))


def main(path, seconds):
    out, number = b'', 0
    for start in range(1, seconds - 5, 5):
        out += show(start, number) + clear(start + 4.6, number + 1)
        number += 2
    with open(path, 'wb') as f:
        f.write(out)


if __name__ == '__main__':
    main(sys.argv[1], int(sys.argv[2]))
