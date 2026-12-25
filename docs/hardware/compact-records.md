# Compact draw records

Status: protocol 0.4, implemented in the RTL, the reference model and the host
encoder since 2026-12-24, with the effects word added the same day.
[GPU_CONTROL.md](../../GPU_DOCUMENTATION/GPU_CONTROL.md#6-draw-records)
is the programmer's description; this page keeps the exact format, the design
differences and the measurements behind it. No older record kind is decoded.

A record is 3 to 26 little-endian 32-bit words. It holds the outline, the
drawing state and only the values the GPU cannot work out for itself. The GPU
derives edges, bounds, the top-left rule, the winding, the per-tile window and
every value at the window's corner.

## Tile reference

| Bits | Meaning |
|---|---|
| 22:0 | record byte address in the heap, 4-byte aligned |
| 23 | 0 |
| 28:24 | record length in words, 3 to 26 |
| 31:29 | 0 |

A zero length, a set reserved bit, an unaligned address or a range outside the
heap faults with code 3. Any other length that does not match the record
faults with code 6.

## Record

Words appear in this order; bracketed groups are present when the header says
so.

1. **Header.** 23:0 color (RGB888, red in the low byte), 25:24 kind
   (0 triangle, 1 rectangle, 2 line, 3 sprite), 26 second triangle, 27
   textured, 28 key/pitch word, 29 scissor, 30 corner colors, 31 depth words.
2. **[Scissor]**, two words: `x0 | y0 << 16`, then `x1 | y1 << 16`, in whole
   pixels, end exclusive. Without it, the outline and the screen are the
   only limits.
3. **[Texture]**: 20:0 base address / 4, 24:21 log2 width, 28:25 log2 height,
   29 repeat U, 30 repeat V, 31 zero.
4. **[Key/pitch]**: 15:0 color key, 31:16 pitch / 4. Without this word the
   pitch is twice the width.
5. **Points**: 13:0 x, 29:16 y, unsigned, 1/16 pixel, at most 16375. The four
   spare bits (15:14 and 31:30) carry state in the first two points and are
   zero in the others:
   - first point: 14 color write, 15 depth test, 30 depth write, 31 key
     enable;
   - second point: 15:14 depth function (0 less, 1 less or equal, 2 always),
     30 cull, 31 effects word.
6. **[Effects]**: 23:0 added color (RGB888), 28:24 opacity 0 to 16, 30:29
   blend (0 replace, 1 opacity, 2 additive, 3 darken), 31 zero. An opacity
   above 16 is malformed in every mode.
7. **[Depth]**
   - textured triangles: one plane (below), whose value is unsigned D24.8;
   - other triangles: one unsigned D24.8 depth per corner;
   - rectangles, lines, sprites: one D24.8 constant, of which bits 31:8 count.
8. **[Corner colors]**: one RGB888 word per corner, triangles only; 31:24 is
   the corner's amount of added color.
9. **Texture planes**, textured triangles only: `q`, `u`, `v`.

A **plane** is three words: the value at the third corner, the change per
pixel in x and the change per pixel in y. Apart from a depth value, each word
is a scaled integer: 31:4 signed mantissa `m`, 3:0 shift `k`, meaning
`m * 16 * 2^k`. A shift above 11 reads as zero.

Points by kind:

| Kind | Points |
|---|---|
| triangle | corners 0, 1, 2 |
| two triangles | corners 0 to 3 of a strip: (0,1,2) and (1,2,3) share the supplied planes; gradients of corner depths and colors are worked out per triangle |
| rectangle | first corner, end corner (exclusive): pixel edges are `16 * x` |
| line | both end pixels at their centers: `16 * x + 8` |
| sprite | source position `16 * u`, first corner, end corner |

A triangle whose signed area is negative is culled when requested; the second
triangle of a strip has the opposite winding and is judged accordingly.

## Arithmetic

With `S = 16 * pixel + 8 - corner2` per axis, a plane's value at a pixel is
`value + floor((gx * Sx + gy * Sy + 8) / 16)`.

Gradients from corner values (untextured depth and corner colors) use the rule
of `reference/src/setup.cpp`: `sign * min(floor(|N| * 4096 / |area| + 1/2),
2^42 - 1)`. A corner color `c` enters as the depth-like value `c << 8`.

The added-color amount is an eighth plane, treated exactly like a corner color.
Its plane is set up only for a textured triangle with corner colors whose
added color is not black. Per 8-bit channel, rounded once:

`shaded = min(255, round((texture * corner + added * amount) / 255))`

Blending works on the packed RGB565 channels, after the depth test and color
key and in draw order: `min(max, (new * A + old * B + 128) >> 8)`, with

| Blend | A | B |
|---|---|---|
| opacity | `16 * opacity` | `256 - 16 * opacity` |
| additive | `16 * opacity` | 256 |
| darken | 0 | `new` expanded to 8 bits by bit replication, plus its top bit |

Stepping wraps: depth keeps 42 bits, each color and the amount 28, `q` 40 and `u`, `v` 45. A
covered pixel lies inside the triangle, so its value lies between the corner
values and is exact; only values outside the triangle can wrap. A plane that
does not match its own corners gives wrong values or, for a bad `q`, `u` or `v`, the existing texture fault; never an
out-of-range memory access.

## Differences from the 320-byte records

- "Texture without modulation" is a white color.
- Texture sizes are powers of two, as before, but now by construction.
- A sprite whose source runs past its texture is clamped by the texture unit
  instead of faulting.
- Rectangle edges may be fractional; they follow the pixel-center rule.

## Uploads during a pass

`DRAW_PASS` retires as soon as its descriptor is accepted. While the pass
draws:

- a `WRITE_HEAP` runs if bit 31 of its length word is set, and otherwise waits
  for the pass to end;
- one `PRESENT` of the pass's own target is accepted. It swaps at the first
  vertical blank after the pass ends, and marked uploads keep running;
- every other command waits, so `FENCE` still means "the pass has ended".

`completed_sequence` stays at the last command before the pass until it ends.

The mark is a promise that the running pass reads none of the written bytes.
Software therefore needs two banks for records, reference lists, the tile
table and the descriptor. Breaking the promise can give a wrong picture or a
record fault, never an access outside the heap.

A fault or abort in either the pass or an upload stops both, as before.

The C++ system model accepts marked uploads but runs every command in order, so
it checks results, not the overlap. The RTL harness (`overlap_test` in
`reference/rtl/main.cpp`) checks the overlap itself.

## Effects word in the models

The reference model (`Blend`, `RenderState::added_color`), the encoder and the
RTL implement it. The older C++ block and system models reject such draws and
keep reporting feature mask `0x1FF`; the RTL reports `0x3FF`. Capability offset
16 stays 100 bytes: the largest record without the effects word.

## Measured (2026-12-24)

Complete `tang20k_top`, Gowin V1.9.8.11, 58.5 MHz core, current board pins and
timing constraints. The image was written to
the board on 2026-12-24; the user reported that it works 100%.

| Build | Logic cells | BSRAM | Core clock reached |
|---|---|---|---|
| Published image (320-byte records) | 19,620 (95%) | 42 | 58.7 MHz |
| Compact records | 16,340 to 16,421 (79-80%) | 40 | 57.8, 59.4, 65.8 MHz |
| Compact records and overlap | 16,205 to 16,452 (79-80%) | 40 | 59.2, 60.2, 63.3 MHz |
| The same with one timing fix (image `dc428694`) | 16,482 (80%) | 40 | 69.1 MHz |

These used `POWERUP_CYCLES` 12000, `REFRESH_INTERVAL` 908 and place/route
options 1/2. The repository image now has a 67.5 MHz core, setup of the next
draw and the effects word: 17,131 cells (83%), 41 BSRAM, 76.237 MHz reached,
constants 13600 and 1046. It is on the board since
2026-12-24, and the user reported on 2026-12-25 that it works;
[section 12](../../GPU_DOCUMENTATION/GPU_ARCHITECTURE.md#12-native-resource-accounting-and-current-fit)
of the architecture guide has the details.

Simulated GPU time per frame, uploads included:

| Scene | 320-byte records | Compact | Compact and overlap |
|---|---|---|---|
| MC10 turning | 52.0 ms | 31.3 ms | 29.2 ms |
| HL1 c1a0 | 38.9 ms | 27.2 ms | 25.3 ms |
| DRIVE LAB market | 54.2 ms | 43.0 ms | 40.3 ms |
