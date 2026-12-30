# Baukode: a code of shapes and colors

A code that one person shows on a screen and another reads with a camera, drawn as a Bauhaus
composition instead of a QR code. It carries any text up to about 180 bytes, and the links of a
messenger in a shorter form, in a square or a rectangle of 7 to 24 cells a side, with error correction.
The JavaScript here is the reference; ports are checked against `shared/`.

## Start

Open `index.html` in a browser; there is no build step and nothing comes from the network. For the
camera in browsers that refuse it to local files, serve the folder and open the address on the same
computer (another device needs https):

```sh
python3 -m http.server 8080 --bind 127.0.0.1   # then http://127.0.0.1:8080
node --test test/*.test.js                  # codec, vectors and pictures (these need ImageMagick)
node bench/bench.js                            # reading the 9 x 9; --set sizes, --set traps: the rest
node bench/make-shared.js                      # writes shared/ again (ImageMagick, rsvg-convert)
```

| File | What |
|---|---|
| `src/codec.js` | sizes, layout, check, error correction: a kind and bytes to cells and back |
| `src/content.js` | what the bytes mean: any text, and the TaoS links; `encode` and `decode` |
| `src/draw.js` | geometry and SVG |
| `src/recognize.js` | from pixels to symbols |
| `src/app.js` | the page |

The first four run in node and in a browser and need nothing else: they are what a port follows.
Which TaoS links they stand for and how a client treats what it read: `docs/protocol.md` "Baukode".

The broker's landing page has the first three in one file: after a change, run
`cat Baukode/src/{codec,content,draw}.js > Server/web/baukode.js` in the root (a test compares them).

## Use

```js
const figure = encode('https://example.org', { aspect: 16 / 10 }); // { width, height, kind, parity, word, cells }
toSVG(figure, 440);
const got = recognize({ width, height, data }); // RGBA bytes; { ok, kind, text, mark, ... }
```

- `encode(text, { width, height })`: exactly that size. `{ aspect }` (width / height): the smallest size of
  about that proportion. Nothing: the smallest square. `mark` (0–255) is kept by a contact code only.
- It throws `BaukodeError` with a `code`: `empty`, `bad-text` (a zero character, half of a surrogate pair),
  `bad-size`, `too-small`, `too-long` (for every size of this proportion). `needs` is a size that would do,
  or null.
- `decode` and `recognize` give `kind` (`contact`, `invite`, `transfer`, `safety`, `text`), the exact `text`,
  and `mark` (null unless it is a contact). **A Baukode can hold any text, as a QR can: treat what was read
  as untrusted input**, whatever `kind` says.

## Format, version 1

### Figure

The unit is one cell. The grid is `W` × `H` cells; around it a black frame 0.25 wide; around that a cream
field 0.75 wide, which belongs to the figure. The whole is (W + 2) × (H + 2). Every cell and shape has a
black outline 1/27 wide, centered on its edge.

| Color | Number | Value |
|---|---:|---|
| black | 0 | `#0d0d0d` |
| blue | 1 | `#1a4bb8` |
| yellow | 2 | `#e8b516` |
| red | 3 | `#e03a1e` |
| cream (ground, never data) | 4 | `#f0ece6` |

| Shape | Number | Drawn on cream |
|---|---:|---|
| square | 0 | fills the cell |
| circle | 1 | radius 0.36, in the middle |
| triangle A | 2 | half of the cell; right angle top left, or top right where row + column is odd |
| triangle B | 3 | half of the cell; right angle bottom right, or bottom left where row + column is odd |

A data cell holds 4 bits, its **symbol**: `color * 4 + shape`. A reference cell is a full square of its
color with a dot of radius 0.14, cream (black on the cream one).

### Sizes

`W` and `H` are independent, each **7 to 24**, and the figure may have at most 255 bytes, which leaves 321
sizes (not 23 × 24, 24 × 23 and 24 × 24). There is one rule for all of them. Rows and columns count from 0;
all divisions round down.

**Reference cells.** Corners: top left black, top right red, bottom right blue, bottom left yellow. The
middle one, cream: row `H / 2`, column `W / 2`. Then the grid is divided into `down` × `across` blocks,
`down = max(2, (H + 3) / 6)`, `across = max(2, (W + 3) / 6)`. For every block (i, j), row by row:

1. row = `(2i + 1) * H / (2 * down)`, column = `(2j + 1) * W / (2 * across)`.
2. If i + j is even, the column moves by `sign(across - 1 - 2j)`, otherwise the row by `sign(down - 1 - 2i)`:
   one step towards the middle.
3. If it touches the middle cell or is it (both distances at most 1), it is left out.
4. Otherwise it is a reference cell. Its color is blue, yellow, red, black, blue … in the order of the
   cells that were not left out.

**Bytes.** Walk through the rows from the top, the first from left to right, the next from right to left,
and so on, skipping reference cells. Every two cells on the way are one byte of the codeword, the first
with the high four bits. They are neighbours, or have one reference cell between them. If one cell is left
at the end, it carries nothing and is drawn as a red circle (symbol 13).

With `R` reference cells there are **N = (W · H − R) / 2 bytes**.

**Parity.** `P = 2 * ceil(N * share / 96)` for a share of 12, 16, 21 or 27 (48ths: a quarter, a third, 7/16,
9/16). The encoder takes the largest that leaves room; the reader tries all four. **Content: at most
N − P − 7 bytes.** A size the encoder chooses has a share of at least 21; if no size of the proportion holds
the content so, it takes the largest one with whatever share is left. A share of 12 or 16 is otherwise for
a size that was asked for.

Sizes for a proportion: for the short side from 7 up, the long one is `floor(short * ratio + 0.5)`, with
ratio = aspect or 1 / aspect, whichever is at least 1.

| Size | Reference cells | N | P at 12, 16, 21, 27 | Most content, bytes at 12 and at 21 |
|---|---:|---:|---|---|
| 7 × 7 | 9 | 20 | 6, 8, 10, 12 | 7 and 3 |
| 8 × 8 | 9 | 27 | 8, 10, 12, 16 | 12 and 8 |
| 9 × 9 | 9 | 36 | 10, 12, 16, 22 | 19 and 13 |
| 10 × 10 | 9 | 45 | 12, 16, 20, 26 | 26 and 18 |
| 12 × 12 | 9 | 67 | 18, 24, 30, 38 | 42 and 30 |
| 14 × 14 | 9 | 93 | 24, 32, 42, 54 | 62 and 44 |
| 16 × 16 | 13 | 121 | 32, 42, 54, 70 | 82 and 60 |
| 18 × 18 | 13 | 155 | 40, 52, 68, 88 | 108 and 80 |
| 19 × 19 | 13 | 174 | 44, 58, 78, 98 | 123 and 89 |
| 20 × 20 | 13 | 193 | 50, 66, 86, 110 | 136 and 100 |
| 23 × 23 | 21 | 254 | 64, 86, 112, 144 | 183 and 135 |
| 13 × 8 | 9 | 47 | 12, 16, 22, 28 | 28 and 18 |
| 16 × 10 | 11 | 74 | 20, 26, 34, 42 | 47 and 33 |
| 10 × 16 | 10 | 75 | 20, 26, 34, 44 | 48 and 34 |
| 20 × 8 | 10 | 75 | 20, 26, 34, 44 | 48 and 34 |
| 24 × 7 | 13 | 77 | 20, 26, 34, 44 | 50 and 36 |
| 24 × 15 | 17 | 171 | 44, 58, 76, 98 | 120 and 88 |
| 24 × 22 | 21 | 253 | 64, 86, 112, 144 | 182 and 134 |

`too-small` suggests the smallest size of the proportion W / H that would do by the rule above, else the
smallest square. `too-long` for a proportion suggests the smallest square.

### Bits

| Bytes | Field |
|---|---|
| 0 | version (high 4 bits, `1`), kind (low 4 bits) |
| 1 … | content, then zeros up to the check |
| the 6 before the parity | check: the first 6 bytes of SHA-256(`baukode/1:` + all bytes before the check) |
| the last P | Reed–Solomon parity |

One block over GF(256): polynomial `0x11d`, generator roots 2⁰ … 2^(P−1), systematic, byte 0 is the highest
power. Then byte *i* is XORed with byte *i* of the mask: SHA-256(`baukode/mask0`), SHA-256(`baukode/mask1`)
… one after another.

### Content

Bit strings are filled from the highest bit of each byte; unused bits at the end are zeros.

| Kind | Name | Content |
|---:|---|---|
| 0 | contact, `taos://contact-bundle/<16 characters>` | server mark (1 byte), the code as 12 bytes |
| 1 | invite, `taos://invite?server=<origin>&code=<code>` | origin, token |
| 2 | transfer, `taos://link-device?v=2&server=<origin>&t=<id>&s=<43>&k=<43>` | origin, token, 32 bytes, 32 bytes |
| 3 | safety, `taos://safety-code/<account>/<account>/<60 digits>` | 32 bytes, 32 bytes, 25 bytes |
| 4 | text | UTF-8 |
| 5 | short text | six bits a character |

- **Token**, 1–64 base64url characters: a byte with the length, then six bits a character (their place in
  the base64url alphabet). When the bits behind the last whole byte are zeros, or there are none, bit 7 of
  the length is set and only the whole bytes follow; so 22 characters that stand for 16 bytes take 17.
- **Origin**, `http(s)://host[:port]`, percent-encoded in the link (everything but `A–Z a–z 0–9 - . _ ~`,
  capital hex digits): a byte `form * 64 + length`, then by form: 0, https: the host; 1, https: the host and
  a port; 2, http: the host and a port (0: none); 3: the whole origin in ASCII, for hosts with other
  characters (`[::1]`, `_`). In forms 0–2 the host is six bits a character with `_` in the place of `.`;
  a port is 2 bytes, high first, 1–65535 without zeros in front. The length is that of the host (form 3:
  of the origin), at most 63.
- **Account id**: base62 (`0–9 A–Z a–z`) of a 32-byte number, without zeros in front (`0` for zero). The
  60 digits are one number in 25 bytes.
- **Short text**: 0 ends it, 1–61 are `a–z`, `0–9`, a space, the characters `` .,-_/:?&=%#+@!'"();*~$ ``, a line feed and `|`, in this order; 62 is
  `https://` wherever it stands, 63 makes the next letter a capital. It is used when every character has a value and it takes fewer bytes than UTF-8.

**One text has one spelling.** The encoder writes a link as kind 0–3 only if unpacking gives the very same
text; every other link is text (4 or 5) and comes back letter for letter as well: another order of
parameters, an unencoded server, a contact link with `?server=`. After reading, a decoder encodes the text again
and refuses the figure unless it gets the same kind and bytes, with zeros behind them. An unknown version or kind is refused.

**The server mark** is the first byte of SHA-256 of the server's origin, trimmed, in lower case, without
trailing `/`. A contact code does not name its server; one byte lets the app say "this contact is on another
server" at once. It is a hint: one other server in 256 has the same mark.

What the usual contents take, with a host of 16 letters:

| Content | Bytes | Square | 16:10 |
|---|---:|---|---|
| contact | 13 | 9 × 9 (P 16 of 36) | 13 × 8 |
| invitation, code of 20 | 29 | 12 × 12 (30 of 67) | 16 × 10 |
| transfer | 94 | 20 × 20 (86 of 193) | 24 × 15 (58 of 171, a third) |
| safety code | 89 | 19 × 19 (78 of 174) | 24 × 15 (58 of 171, a third) |

### Error correction when reading

2 × errors + erasures ≤ P. Order the bytes by the smaller confidence of their two cells, the least sure
first (equal ones by number). With `step = max(2, 2 * (P / 16))`, try 0, step, 2 · step … erasures and at last
P − 2; in every round all four shares, the smallest first. The last 2 parity bytes are never used up: with
all of them erased any input is a codeword. The first result with a right check, version, kind and spelling
is taken. The roots of a smaller P are roots of a larger one, so one row of syndromes serves all.

## How it is read

1. Take the brightest of R, G and B at each pixel, where only black stays dark. Threshold against the
   local mean with several windows; outline dark areas (the frame) and light ones (the field).
2. Reduce an outline's convex hull to four sides, dropping the side that costs the least area: a corner
   under a finger grows back. If that fails, vote for straight lines with their outward direction and
   take four that face outwards all around. A field's outline is followed inwards to the frame. A frame
   must be darker than its field along its sides.
3. **Count the cells.** The proportion of a tilted rectangle says little, so the sizes are not taken from
   it. Straighten the frame to a unit square and add up how much the picture changes along 28 lines each
   way: the outlines of `n` cells stand at (0.25 + i) / (n + 0.5). For every n from 7 to 24, how far these
   places stand out over the rest (`countScores`); the right n nearly always comes first.
4. For the best pairs, both ways round and in both turns each, look at the reference cells only. The
   right size and turn fit far better than the others.
5. Refine the sides to a fraction of a pixel. Fit the light as a plane through the cream field and divide
   by it. The reference cells give the colors; surely read cells then correct them. If nothing was read
   and the sides moved, count once more: on a strip an error of half a cell at one end spoils the count.
6. Compare 9 × 9 points of each cell with all 16 symbols at five levels of blur. The lead over the
   runner-up, and the neighbours' leads, order the bytes for erasure.

### For a port

Arrays are plain and typed; nothing depends on the language. Only the order of attempts and the thresholds
matter, not the last digits of a float. The constants:

| Constant | Value | Meaning |
|---|---|---|
| `PASSES` | 8 rows | window, factor and gap of the thresholds, in this order |
| search sizes | up to 800 px, then larger up to 2600 | in which halved pictures the frame is looked for |
| `minSide` | 40 px, short side 16 | the smallest outline, in the halved picture |
| support | 0.35, 0.6 | sides darker inside: below the first refused, below the second refined first |
| `LEAST_SCORE`, `SCORE_GAP` | 2.5, 4 | cell counts: the least sum of both ways, the most behind the best |
| `COUNTS`, `PAIRS` | 3, 5 | counts considered each way, pairs of them |
| `LOOK_COST`, `REF_COST` | 0.3, 0.24 | misfit of the reference cells before and after refining |
| `SURE_COST` | 0.06 | so good that no other size is tried |
| cell size | 14 px | the smallest halved picture that still has this is sampled |
| `BLURS` | 0.03 … 0.25 of a cell | the sharpness of the templates |

Give a live camera a `budget` (the page: 150 ms a frame): a frame that cannot be read takes the longest.
Use a camera picture of at least 1280 × 720.

**Memory** for 1280 × 720 counted from the array sizes, not profiled, beside the picture itself (3.7 MB): 1.2 MB of halved copies; the first search at
640 × 360 about 5 MB; a search at full size, which only small or spoiled figures need, about 19 MB, of
which 7.4 MB is `integral` (32-bit integers would do and halve it) and 3.7 MB each `labels` and `stack`.
One figure's samples: 972 bytes a cell, 0.5 MB for 23 × 23. The templates: under 60 KB.

## Shared test data

- `shared/baukode_vectors.json`: `sizes` (all 321), `layouts` of ten, `figures` (text, options, content
  bytes, codeword, cells), `refused` texts with their errors, `damaged` grids with confidences and what
  must come out, `marks`. Its `about` says how cells are written.
- `shared/baukode_pictures/`: 28 pictures and `expected.json`; five of them must be refused. The reference
  reads each also after shrinking, turning, blurring, darkening and packing it again, with at least 30% of
  the parity unused, so a port that misses one has a mistake.

## Measured

Synthetic pictures: clutter, a figure at any turn, perspective, light, blur, noise 3. Seed 90210, which was
not used while the recognizer was being written, on an Apple silicon Mac busy with other work.
`bench/conditions.js` has every number. A misread would be a wrong text accepted.

### Larger figures and rectangles

`node bench/bench.js --set sizes --trials 16 --seed 90210`: 900 × 700 pictures, the figure's longer side (field
included) 400 px unless the row says otherwise, tilted by 15°. 12 × 12, 16 × 10 and 10 × 16 hold an
invitation (P 30–34 of 67–75), 20 × 20 a transfer (86 of 193), 23 × 23 a note of 60 Russian letters (its size
was asked for; 112 of 254), the strips a web address (P 44 of 75 and of 77).
Each cell: read · bytes corrected, mean.

| Condition | 12 × 12 | 20 × 20 | 23 × 23 | 16 × 10 | 10 × 16 | 20 × 8 | 24 × 7 |
|---|---:|---:|---:|---:|---:|---:|---:|
| 300 px | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| 400 px | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| 600 px | 100% · 0.0 | 100% · 0.0 | 100% · 0.2 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| 200 px | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| 150 px | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| tilt 35 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| tilt 50 | 100% · 0.0 | 100% · 0.0 | 100% · 3.5 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 1.4 |
| blur 1.5 px, 300 px | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| blur 2.5 px, 300 px | 100% · 0.0 | 100% · 1.3 | 100% · 8.3 | 100% · 0.0 | 100% · 0.0 | 100% · 0.6 | 100% · 5.8 |
| blur 4 px | 100% · 0.0 | 100% · 13.1 | 100% · 27.6 | 100% · 0.2 | 100% · 0.6 | 100% · 7.5 | 100% · 13.3 |
| motion 6 px | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| noise 25 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| night mode | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| deep night, noise 12 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| light falls off 6:1 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| hard shadow -50% | 100% · 1.2 | 100% · 1.1 | 100% · 0.9 | 100% · 0.5 | 100% · 0.7 | 100% · 0.3 | 100% · 0.9 |
| screen waves 15% | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| JPEG q15 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| glare 3% | 100% · 5.2 | 100% · 13.2 | 100% · 17.8 | 100% · 5.4 | 100% · 5.7 | 100% · 4.3 | 100% · 4.7 |
| glare 6% | 100% · 9.8 | 100% · 27.2 | 100% · 34.8 | 100% · 10.4 | 100% · 10.1 | 100% · 9.5 | 100% · 11.4 |
| glare 10% | 100% · 14.9 | 100% · 36.3 | 100% · 50.0 | 94% · 13.5 | 100% · 14.9 | 100% · 11.8 | 100% · 13.4 |
| finger, side 10% | 100% · 7.5 | 100% · 21.4 | 100% · 27.2 | 100% · 9.1 | 100% · 9.0 | 100% · 8.9 | 94% · 9.1 |
| finger, side 20% | 100% · 15.7 | 100% · 44.9 | 100% · 55.6 | 100% · 17.5 | 100% · 17.5 | 100% · 17.3 | 88% · 17.1 |
| finger, corner 10% | 100% · 6.9 | 100% · 20.6 | 100% · 27.0 | 100% · 7.5 | 100% · 8.6 | 100% · 7.9 | 100% · 7.8 |
| lens bend 1% | 100% · 0.0 | 100% · 0.0 | 100% · 0.4 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 |
| everyday, 300 px | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.0 | 100% · 0.2 |
| evening, 350 px | 100% · 0.0 | 100% · 0.0 | 100% · 0.9 | 100% · 0.0 | 100% · 0.0 | 100% · 0.1 | 100% · 2.4 |
| careless, 400 px | 100% · 12.9 | 100% · 34.8 | 100% · 39.9 | 100% · 11.4 | 100% · 13.9 | 100% · 12.6 | 100% · 10.8 |

**3132 of 3136 read, no misreads.** Median 14 ms a picture, 95% within 60 ms.

How narrow a figure may be: 36 pictures each with a finger from the side over 5, 10, 15 and 20% of it. Read
of these 144: 12 × 12, 16 × 10 and 20 × 8 all, 24 × 7 126. What fails on the strip is finding the frame when the
finger lies across a short side of seven cells. Up to about 20 × 8 a rectangle reads like a square of the
same area; use 24 × 7 only where nobody holds the edge.

All 321 sizes, two pictures each at 35°, 320 and 420 px, uneven warm light, noise, JPEG, one of them with a reflection over
3%, filled as far as a third of parity allows: 641 of 642 read, no misreads (the miss: 7 × 14).

As saved pictures (160 to 2048 px, on nothing, white and black) and in a screenshot of 1200 × 2600 with the
figure 700 px wide, light and dark: ten figures from 9 × 9 to 24 × 7 and 7 × 20, 180 pictures, all read, in 5–36 ms.

Why 7/16 of parity (at 400 px, 18 pictures each): with a third, a reflection over 15% or a finger over 30%
took 17–50% of the figures; the next size with 7/16 read 94–100% of them, and blur cost nothing.

| | transfer 18 × 18, a third | transfer 20 × 20, 7/16 | invitation 11 × 11, a third | invitation 12 × 12, 7/16 |
|---|---:|---:|---:|---:|
| glare 15% | 83% | 100% | 61% | 100% |
| glare 20% | 67% | 83% | 67% | 72% |
| finger 30% | 56% | 94% | 50% | 100% |
| careless, with a finger | 61% | 100% | 67% | 89% |

### 9 × 9

`node bench/bench.js --trials 25 --seed 90210`: 800 × 600, the figure 260 px wide unless a row says otherwise.

| Condition | Level | Read | Bytes corrected, mean | Time, median ms | QR level M | QR level H |
|---|---|---:|---:|---:|---:|---:|
| size, px | 200 | 100% | 0.0 | 35 | 100% | 100% |
| size, px | 160 | 100% | 0.0 | 24 | 100% | 100% |
| size, px | 130 | 100% | 0.0 | 21 | 100% | 100% |
| size, px | 110 | 100% | 0.0 | 23 | 100% | 100% |
| size, px | 90 | 100% | 0.0 | 22 | 100% | 100% |
| size, px | 75 | 100% | 0.0 | 29 | 68% | 28% |
| size, px | 520 | 100% | 0.0 | 17 | 100% | 100% |
| tilt, deg | 0 | 100% | 0.0 | 19 | 100% | 100% |
| tilt, deg | 30 | 100% | 0.0 | 23 | 100% | 100% |
| tilt, deg | 45 | 100% | 0.0 | 26 | 100% | 100% |
| tilt, deg | 55 | 100% | 0.0 | 24 | 92% | 80% |
| tilt, deg | 65 | 100% | 0.0 | 23 | 40% | 44% |
| blur, sigma px | 2 | 100% | 0.0 | 28 | 100% | 100% |
| blur, sigma px | 3 | 100% | 0.0 | 37 | 100% | 92% |
| blur, sigma px | 4 | 100% | 0.0 | 41 | 0% | 0% |
| blur, sigma px | 5 | 100% | 1.8 | 93 | 0% | 0% |
| blur, sigma px | 6.5 | 68% | 6.4 | 115 | 0% | 0% |
| motion, px | 6 | 100% | 0.0 | 26 | 100% | 100% |
| motion, px | 10 | 100% | 0.2 | 24 | 100% | 96% |
| motion, px | 15 | 68% | 4.7 | 401 | 12% | 0% |
| noise, sigma | 12 | 100% | 0.0 | 26 | 100% | 100% |
| noise, sigma | 25 | 100% | 0.0 | 22 | 100% | 100% |
| noise, sigma | 40 | 100% | 0.0 | 35 | 100% | 100% |
| light | warm | 100% | 0.0 | 27 | 100% | 100% |
| light | cold | 100% | 0.0 | 23 | 100% | 100% |
| light | night mode | 100% | 0.0 | 31 | 100% | 100% |
| light | deep night | 100% | 0.0 | 31 | 100% | 100% |
| light | night + noise 12 | 100% | 0.0 | 32 | 100% | 100% |
| exposure | x0.25 | 100% | 0.0 | 29 | 100% | 100% |
| exposure | x0.08 | 100% | 0.0 | 27 | 100% | 100% |
| exposure | x1.6 | 100% | 0.0 | 24 | 100% | 100% |
| exposure | x2.5 | 100% | 0.0 | 23 | 100% | 100% |
| contrast | 50% | 100% | 0.0 | 22 | 100% | 100% |
| contrast | 30% | 100% | 0.0 | 14 | 100% | 100% |
| contrast | 15% | 100% | 0.0 | 51 | 100% | 100% |
| light falls off | 3:1 | 100% | 0.0 | 27 | 100% | 100% |
| light falls off | 8:1 | 100% | 0.0 | 23 | 100% | 100% |
| hard shadow | -50% | 100% | 0.2 | 22 | 100% | 100% |
| hard shadow | -75% | 96% | 9.0 | 30 | 100% | 100% |
| JPEG | q40 | 100% | 0.0 | 22 | 100% | 100% |
| JPEG | q20 | 100% | 0.0 | 21 | 100% | 100% |
| JPEG | q10 | 100% | 0.0 | 25 | 100% | 100% |
| JPEG | q20, 130 px | 100% | 0.0 | 25 | 100% | 100% |
| screen waves | 10% | 100% | 0.0 | 21 | 100% | 100% |
| screen waves | 25% | 100% | 0.0 | 19 | 100% | 100% |
| glare | 5% | 100% | 5.0 | 18 | 48% | 76% |
| glare | 10% | 100% | 8.2 | 20 | 24% | 68% |
| glare | 20% | 64% | 12.3 | 176 | 4% | 12% |
| glare | 30% | 40% | 12.8 | 384 | 0% | 0% |
| finger, side | 10% | 100% | 4.5 | 75 | 52% | 60% |
| finger, side | 20% | 100% | 9.0 | 42 | 0% | 72% |
| finger, side | 30% | 100% | 12.4 | 170 | 0% | 0% |
| finger, corner | 5% | 100% | 1.6 | 45 | 16% | 20% |
| finger, corner | 12% | 100% | 5.2 | 27 | 8% | 8% |
| finger, corner | 20% | 100% | 8.3 | 85 | 0% | 28% |
| mixed | everyday | 100% | 0.0 | 31 | 100% | 100% |
| mixed | evening | 100% | 0.0 | 32 | 100% | 52% |
| mixed | careless | 100% | 7.8 | 44 | 0% | 0% |
| mixed | hard | 60% | 6.9 | 365 | 0% | 0% |

**1424 of 1475 read, no misreads.** Median 27 ms, 95% within 269 ms, with six workers on a loaded machine.
Alone, against the recognizer that knew only 9 × 9, it takes about 1 ms (6–8%) longer: 19.5 ms and 18.4 ms
on the plain scene. On the same seed that one read more under motion of 15 px (84%), glare of 30% (48%) and
"hard" (64%), and less under blur of 6.5 px (28%).

**The QR columns** are from an earlier run (seed 4242): an ordinary QR of the same width under the same
distortions, holding a link of 43 characters (29 modules a side at level M, 37 at H) and read by Apple's
Vision. It is a hint and not a contest: the QR carries more, its reader is made for every kind of picture,
and this one was developed on this very generator.

### Traps

`node bench/bench.js --set traps --trials 40 --seed 90211`: no figure at all, right reference cells with
random data, black and white modules in a frame, a figure with half of its bytes replaced; the last three
in all eight sizes. **0 of 1000 accepted** in 436,740 decoding attempts. With no budget such a picture takes 1–4 s
(median of a row), hence the budget for a camera.

### Where it fails

- Glare over a fifth of the figure: 64% of the 9 × 9 is read, over 30% 40%; the light washes out a wider
  area than its core.
- Blur of more than a quarter of a cell, or motion of more than half a cell. The more cells, the sooner in pixels:
  at 300 px a 23 × 23 already needs corrections with a blur of 2.5 px.
- A finger across the short side of a 24 × 7 strip.
- Everything at once ("hard": 45°, 160 px, night mode, noise and a finger): 60%.
- It needs color. A black and white print or screen filter cannot be read.
- Mirrored pictures are not read.
- Text over about 180 bytes: one Reed–Solomon block has 255 bytes. Several blocks would lift that, but
  grids beyond 24 cells would no longer look like this one.

### Not checked

One person read the 9 × 9 from a screen with a phone's live camera, by hand, and it worked well. No counts,
distances or phone models were recorded, and that was, as far as known, the first version, before the layout changed. **The larger and the rectangular figures have not been read by a real camera.** Everything else is
synthetic; moiré, exposure hunting, rolling shutter and lens blur are missing or simple. The page was
driven in Chromium with files; Safari and Firefox were not tried by a test. Before the apps rely on it:
about 200 photographs, phone to phone, with night mode, tilt, reflections and fingers, half of them of
20 × 20.

## Decisions, and who proposed what

The alphabet, the frame and the checks come from the first version, a contact code of 9 × 9 only.

Two other AI tools, codex and agy, first designed a code independently from the same brief, then
criticized the other proposals; the final choice was made here (Claude).

| Question | codex | agy | Claude | Chosen |
|---|---|---|---|---|
| Grid of a contact | 12 × 12, then 9 × 9 | 9 × 9 | 8 × 8 | **9 × 9** (agy), confirmed below |
| Alphabet | 4 colors × square, circle, 2 triangles | the same | the same | that; all three dropped dots as data |
| Triangles | fixed, then turned by position | fixed | fixed | **turned by position** (codex): livelier, costs nothing |
| References | 2 × 2 blocks in the corners + 8 | corners, their doubles on mid-sides, cream center | corners only, with a dot | **doubles and center** (agy), moved off the axis (agy, round 2), **with dots** (Claude) as the mark of a reference cell; the dots are not used for color |
| Check | CRC-64 | CRC-32, then CRC-48 | CRC-32 | **6 bytes** (agy), from SHA-256, which every client already has |
| Server mark | 12 bits, then 8 | 8 bits | 8 bits | **8 bits** |
| Erasures | up to all parity | up to 14 | 2 parity bytes kept | **2 kept** |
| Reading a cell | 16 blurred templates | separate shape, then color | 16 blurred templates | **templates** |
| Covered corner | lines through what is visible | the same | the same | hull first, lines second |

Overruled: codex's 64-bit check (2 more bytes of parity lost, while 48 bits with the version and kind
already put a chance acceptance millions of years apart for a camera that never stops), its corner
blocks (both critics said they look like a QR), and agy's cross of references on the mid-sides (stiff).
Both critics were right that a single reference per color fails under a finger.

Grids compared at the same width in pixels, mean over 27 harder conditions, 24 pictures each, with an
earlier state of the recognizer:

| Grid, check | Parity bytes | Mean read | Finger 30% | Blur 5 px |
|---|---:|---:|---:|---:|
| 8 × 8, single references, 4 bytes | 12 | 79.9% | 0% | 100% |
| 8 × 8, doubled references, 4 bytes | 10 | 83.6% | 8% | 100% |
| **9 × 9, 6 bytes** | 16 | 86.8% | 75% | 100% |
| 9 × 9, 4 bytes | 18 | 88.7% | 100% | 96% |
| 10 × 10, 6 bytes | 26 | 88.6% | 100% | 71% |
| 12 × 12, 6 bytes | 48 | 84.2% | 100% | 38% |

9 × 9 keeps the shapes large and has no weak side; the 4-byte check would read a little more, but the
rule was that a wrong read must never pass.

When it became a code of any size (decided here):

- **One layout rule, computed.** It puts the reference cells of the 9 × 9 where they were; its pairs of
  cells run along the rows now instead of a hand-made table, which changed the 9 × 9 before anything
  shipped.
- **No size mark in the figure.** The outlines of the cells already say it, and a mark could be covered.
- **Four shares of parity** instead of a length field, which would itself have to survive damage.
- **Text in six bits** earns its place: `https://example.org` fits 9 × 9 so and needs 11 × 11 in UTF-8.
- **One block of 255 bytes.**
