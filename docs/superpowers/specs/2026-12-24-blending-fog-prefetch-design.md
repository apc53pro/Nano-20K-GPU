# Blending, added color and faster drawing

Status: built on 2026-12-24 with every feature permanent (the macros are gone),
at a 67.5 MHz core clock. The board gates and simulations pass; it was flashed
the same day, and the user reported on 2026-12-25 that it works. The MPC-2350
draw SDK can send the effects since 2026-12-25, and the user reported that its
color check passes on the board. The numbers
in section 5 are the prototype's, at 58.5 MHz. The guides in
`GPU_DOCUMENTATION/` describe the result and its measurements.

## What it is for

- **Speed:** the GPU spends 18 to 33% of its drawing time fetching and
  preparing triangles while it draws nothing.
- **Transparency:** water, glass, ice, fades, explosions, glows, shadows. Today
  games use dot patterns, hard switches, or leave these out.
- **Fog and colored light on textures:** corner colors can only darken a texture.

Left out on purpose: opacity per texture pixel. Additive, darken and the color
key cover most of its uses, and it needs a new texture format with fewer
colors. It could use the same mixing hardware later.

## Decisions

| Question | Choice | Why |
|---|---|---|
| Kinds of blending | Opacity, additive, darken | One formula covers all three |
| Fog | A general "added color", not a fog unit | Same result with less math; also gives highlights, flashes and glow |
| Where the settings live | One optional word per record | Draws without effects stay the same size |
| Speed | Prepare the next triangle while drawing | Best measured gain for its cost |
| Clock | Raise it last | Each change moves the timing |

## 1. Prepare the next triangle while drawing

The renderer keeps its own copy of the triangle it is drawing. The record
reader and setup unit then work on the next one: its planes go to the unused
half of the same memories and its edge values wait in registers.

- A tile is stored only after its last draw has finished.
- Drawing order and pictures do not change.
- No change to records, firmware or programs.
- When a list holds a bad record, the draws before it may still be running when
  the fault is raised. The pass fails as before, but if both an earlier draw and
  a later record are faulty, either fault code may be reported.

## 2. The effects word

Bit 31 of the second point (reserved until now) says that one extra word
follows the points. A record is then up to 26 words.

| Bits | Meaning |
|---|---|
| 23:0 | added color, red in the low byte |
| 28:24 | opacity, 0 to 16 |
| 30:29 | 0 replace, 1 opacity, 2 additive, 3 darken |
| 31 | zero |

An opacity above 16 or a set bit 31 makes the record faulty (code 6). Records
without the word mean exactly what they do now.

## 3. Blending

Per RGB565 channel, `result = min(max, (new * A + old * B + 128) >> 8)`:

| Mode | A | B |
|---|---|---|
| Opacity | `16 * opacity` | `256 - 16 * opacity` |
| Additive | `16 * opacity` | 256 |
| Darken | 0 | the new channel as 8 bits, with 255 meaning 256 |

- It works for triangles, rectangles, lines and sprites, textured or not.
- Depth test, depth write and the color key work as they do for solid draws.
  Programs should draw solid things first, then transparent ones from back to
  front with depth write off.
- The old color comes from the tile memory on the chip, so blending adds no
  SDRAM traffic. A tile's stored picture is loaded only when the pass asks for it.
- Blended rectangles without a texture draw one pixel per clock instead of two.
- A strip whose two triangles overlap blends twice where they overlap.

## 4. Added color

For textured triangles with corner colors, the unused top byte of each corner
color is an amount from 0 to 255. It varies smoothly across the triangle:

`color = min(255, (texture * corner color + added color * amount) / 255)`, rounded once.

- **Fog:** the program scales the corner colors by `1 - fog`, puts `fog` in the
  amount, and uses the fog color as the added color.
- It is worked out before blending, so distant water can be both foggy and
  transparent.
- An added color of zero skips the extra setup work.
- Untextured triangles do not need it: the program can put the final color in
  the corners. Sprites and rectangles do not have it.

## 5. Measured

### Drawing time, simulated at 58.5 MHz

Recorded game frames, all pictures identical to today's:

| Frame | Now | Preparing ahead | Change |
|---|---|---|---|
| DRIVE LAB, bank | 38.8 ms | 30.9 ms | -20% |
| DRIVE LAB, market | 37.6 ms | 29.7 ms | -21% |
| Minecraft, forest | 27.2 ms | 22.1 ms | -19% |
| Minecraft, turning | 26.1 ms | 22.0 ms | -16% |
| Minecraft, looking down | 16.5 ms | 14.9 ms | -10% |
| Half-Life, c2a5 | 17.9 ms | 16.1 ms | -10% |
| Half-Life, c1a0 walls | 17.2 ms | 15.5 ms | -9% |
| Half-Life, c1a0 corner | 17.0 ms | 15.1 ms | -11% |
| Half-Life, c1a0 people | 14.2 ms | 12.7 ms | -10% |

GPU drawing only: no uploads and no CPU work. The new features do not slow
frames that do not use them.

A textured mesh filling the screen, with preparing ahead on:

| | 16-pixel squares | 40-pixel squares |
|---|---|---|
| No fog | 15.2 ms | 14.6 ms |
| 50% opacity | 15.3 ms | 14.6 ms |
| Fog as added color | 16.2 ms | 14.8 ms |
| Fog as a second, additive draw | 24.9 ms | 19.4 ms |

One untextured rectangle over the whole screen takes 10.2 ms solid and 12.9 to
13.7 ms blended.

### Logic

Extra resources of each feature alone. Logic is out of 20,736 cells and was
counted by two tools: Gowin on the complete board design (average of three
equivalent builds) and Yosys on the renderer and setup unit.

| Feature | Logic, Gowin | Logic, Yosys | Registers | Block RAM | Multipliers |
|---|---:|---:|---:|---:|---:|
| Preparing ahead | +49 | +138 | +319 | 0 | 0 |
| Opacity | +124 | +144 | +52 | 0 | +6 |
| Additive | +278 | +84 | +69 | 0 | +3 |
| Darken | +11 | +42 | +47 | 0 | +3 |
| The three blends together | +163 | +249 | +53 | 0 | +6 |
| Added color | +191 | +221 | +155 | +1 | +3 |
| **Everything** | **+468** | **+788** | **+561** | **+1** | **+9** |

The same design varies by up to 360 cells between equivalent Gowin builds, so a
single row is only a rough figure; that is why additive alone appears to cost
more than all three. The blends share their hardware, so leaving one out saves
little. The "everything" row and the full builds below are the ones to judge by.

Complete routed boards (Gowin V1.9.8.11, place/route 1/2):

| | Today's image | Preparing ahead only | Everything |
|---|---:|---:|---:|
| Logic | 16,482 (80%) | 16,586 to 16,634 (80 to 81%) | 16,934 to 17,166 (82 to 83%) |
| Registers | 8,250 | 8,571 to 8,573 | 8,812 to 8,816 |
| Block RAM | 40 of 46 | 40 of 46 | 41 of 46 |
| DSP | 61% | 61% | 80% |

### Clock

Highest core clock the tool reports for each complete build. The core runs at
58.5 MHz today, and today's image reports 69.1 MHz.

| Build | Preparing ahead only | Everything |
|---|---:|---:|
| 1 | 70.2 MHz | 65.8 MHz |
| 2 | 70.4 MHz | 62.5 MHz |
| 3 | 61.1 MHz | 74.5 MHz |

All six pass every clock at 58.5 MHz; what remains is reset-release paths, as
in today's image. The spread is luck of placement. The slowest paths are mostly
the existing depth test, texture cache and memory service, not the new logic.
67.5 MHz looks reachable by choosing among builds, but none was built with that
clock, and a tool estimate is not a board test.

These are test builds, not images to flash: the features sit behind macros and
the other board gates were not run.

## 6. Tests

Done on the prototype:

- Preparing ahead alone: the renderer, setup, recovery and whole-GPU suites pass.
- Blending: six random scenes, 429,000 covered pixels in all four modes, against
  the formulas above, 0 wrong. New colors and coverage came from the same RTL
  with blending off, so this checks the mixing, not the drawing itself.
- Added color: 139,000 pixels against the formula with constant amounts, and
  smooth amounts against ordinary corner colors, 0 wrong.
- Each feature built alone gives the same correct pixels as in the full version.
- Effects words with an opacity above 16 or bit 31 set are rejected with code 6.
- With all features off and with all on, the renderer, setup, recovery and
  whole-GPU suites pass, and three recorded game frames are identical to today's.

Needed before a board image:

- The effects word, blending and added color in the C++ reference model, with
  random records compared bit by bit like the existing ones.
- Aborts and faults in the middle of blended draws.
- Both GPU guides, the record format page and the host encoder updated together.
- A complete board build with every gate, then a test on the board.

## 7. Order of work

1. Preparing ahead: finish, full build, board test. It needs no new software.
2. Blending and added color in the RTL, reference model, encoder and guides.
3. Firmware drawing calls, NARMCC and SDK settings; a small test program with
   water, glows, shadows and fog.
4. Raise the clock as far as the finished design allows, with its own board test.
5. Use the features in the games, one at a time.

After step 2 the macros go: the GPU has one fixed set of features.
