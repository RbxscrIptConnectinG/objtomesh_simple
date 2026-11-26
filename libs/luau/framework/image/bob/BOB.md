# BOB image format, version 1

A small layered image format for textures. All numbers are little-endian. Reader / writer: `bob.luau` (`image.libs.bob`).
`image.decode`, `renderer:loadImage` and every `texture = "file.bob"` prop recognise it by its signature, so the file extension does not matter.

## File

```
offset  size  field
0       5     signature: 00 00 42 4F 42  ("\0\0BOB")
5       1     version (1)
6       1     flags: bit 0 = colours are sRGB, bit 1 = a metadata block follows the layer count
7       1     codec of the body (see Codecs): 0 raw, 1 zlib, 2 zstd, 3 lz4, 4 ac, 5 brotli; other ids can be added with bob.registerCodec
8       4     width  (canvas, pixels)
12      4     height
16      4     rawSize    - size of the body after decompression
20      4     storedSize - size of the body as stored (equal to rawSize for codec 0)
24      ...   body (storedSize bytes), compressed with the codec as one block
```

## Body (after decompression)

```
u16   layer count (>= 1)
[ metadata, only when flags bit 1 is set:
  u16 entry count, then per entry: u8 key length, key (UTF-8), u16 value length, value (UTF-8) ]
layer 1 (the bottom one), layer 2, ...
```

### Layer

```
u8    name length, then the name (UTF-8)
i32   x         position of the layer's top-left corner on the canvas (may be negative)
i32   y
u32   width     the layer's own size
u32   height
u8    opacity   0..255
u8    blend     0 normal, 1 multiply, 2 screen, 3 add, 4 overlay
u8    flags     bit 0 = visible
u8    mode      0 gray, 1 gray + alpha, 2 RGB, 3 RGBA, 4 indexed (ignored when depth is 0)
u8    depth     bits per pixel, 0..64 (see below)
[ mode 4 only: u16 palette size (1..256), then that many RGBA8 colours (4 bytes each) ]
[ depth > 0: height rows, each = 1 filter byte + ceil(width * depth / 8) bytes of packed pixels ]
```

| mode | allowed depth | meaning |
|---|---|---|
| any | 0 | the whole layer is opaque black; no palette, no pixel data |
| 0 gray | 1, 2, 4, 8, 16 | one sample per pixel (0 = black, max = white) |
| 1 gray + alpha | 16, 32 | two samples per pixel: 8 + 8 or 16 + 16 bits |
| 2 RGB | 24, 48 | three samples: 8 or 16 bits each |
| 3 RGBA | 32, 64 | four samples: 8 or 16 bits each, alpha not premultiplied |
| 4 indexed | 1, 2, 4, 8 | an index into the layer's palette |

Samples narrower than 8 bits are packed most significant bits first, each row starts on a byte boundary. 16-bit samples are little-endian.
Gray values widen to 8 bits by multiplying (1 bit: x255, 2 bits: x85, 4 bits: x17); 16-bit samples are rounded (`(v * 255 + 32767) // 65535`).

### Row filters (the same idea as PNG)

The first byte of every row selects how it was filtered; `bpp` = max(1, depth / 8) bytes, `a` = byte `bpp` positions to the left (0 at the row start),
`b` = the byte above (0 in the first row), `c` = the byte above-left, all from the *reconstructed* data:

| filter | stored byte = raw byte minus |
|---|---|
| 0 | nothing |
| 1 | `a` |
| 2 | `b` |
| 3 | `(a + b) // 2` |
| 4 | Paeth(`a`, `b`, `c`) (the PNG predictor) |

Arithmetic is modulo 256.

## Flattening

A viewer draws the visible layers bottom to top onto a transparent canvas of the file's size, each with its opacity and blend mode, using the W3C
"source over" rule for non-premultiplied colour (`bob.decode` does this and returns RGBA8). Parts of a layer outside the canvas are cut off.

## Writing

`bob.encode` stores every layer the smallest lossless way unless a layer says `depth = n` (then it forces that layout and may lose data).
It writes up to 32 bits per pixel; files with 48 / 64 bits per pixel come from other tools and are read (reduced to 8 bits per channel).

Smallest file (`effort = "max"`, the default): per layer it also tries the second-best layout and five row-filter strategies (all five per row, or only
none / sub / up / Paeth) and keeps the one that compresses best; the colour of fully transparent pixels is zeroed (`cleanTransparent`); the whole body is compressed
with zstd (level 22), brotli (11) and zlib (9) and the smallest result is stored, or the raw body (codec 0) when no codec makes it smaller.
`effort = "fast"` does one layout, adaptive filters and zlib.

Layer names are unique: if several layers share a name, the one with the most stored pixel data keeps it (the earliest on a tie) and the others are renamed
`name1`, `name2`, ... (names already used by another layer are skipped). Decoders may rely on this.

## Codecs

The codec byte (offset 7) tells the reader how the body is stored; the body is always compressed as one block, `storedSize` bytes long.

| id | name | |
|---|---|---|
| 0 | raw | the body as it is (`storedSize == rawSize`) |
| 1 | zlib | zlib stream (RFC 1950) |
| 2 | zstd | zstd frame |
| 3 | lz4 | lz4 block (needs `rawSize`) |
| 4 | ac | context-mixing arithmetic coder, described below. Optional: the default `codec = "best"` never uses it |
| 5 | brotli | brotli stream |
| 6..255 | | free; `bob.registerCodec(id, name, compress, decompress)` adds one |

A reader that meets an id it does not know must refuse the file. The Paint.NET plugin reads ids 0 to 5 (4 = ac, slowly) and writes 0, 1, 2, 4 and 5.

### Codec 4: ac

Written by `ac.luau` (the reference implementation, `codec = "ac"` or `"smallest"` in `bob.encode`). It predicts every bit of the body from several contexts, mixes the
predictions and codes the bit with a binary arithmetic coder. It is symmetric and works bit by bit, so it is slow to write and to read (about two minutes per megabyte in plain Lua 5.3, less in Zune),
but much smaller than zstd / brotli on pixel data. All arithmetic is integer, so every implementation gets the same bits (the Paint.NET plugin's `BobAc.cs` is a literal port).

```
u8      profile (3: BOB body, 4: BOB body whose header has the metadata flag, 2: row regions given by the encoder, see below)
...     arithmetic-coded body (rawSize bytes are decoded; the decoder reads zeros past the end, so the encoder writes one flush byte and leaves out trailing zero bytes)
```

Profile 1 (an earlier, filtered-domain version) is not readable any more; a reader refuses it. Profile 2 (written by earlier versions of this codec, still readable) stores `varint region count`
and per region `varint start, varint stride, varint rows, u8 bpp` (LEB128: 7 bits per byte, low group first, bit 7 = more) after the profile byte; a region says that `rows` rows of `stride`
bytes (filter byte + packed pixels) start at body offset `start`, `bpp` = `max(1, depth / 8)`; regions are ascending, do not overlap, `stride >= 2`, `1 <= bpp <= 8`, inside the body.

**Profiles 3 and 4 parse the body while coding.** No region table is stored: the coder follows the body layout above (layer count, then per layer: name length, name, x, y, width, height,
opacity, blend, visible, mode, depth, and for depth > 0 the palette count + palette when mode = 4, then the rows; profile 4 skips the metadata block after the layer count first) using the bytes
it has already decoded, so encoder and decoder always agree on what the next byte is. Pixel rows become regions with `stride = 1 + ceil(width * depth / 8)`, `rows = height`,
`bpp = max(1, depth / 8)`; a palette becomes a one-row region of 4-byte entries without a filter byte (the column counter starts at 1). A region that does not fit in the body (or `bpp > 8`,
width or height 0) ends the parsing: the rest is coded as plain bytes, so any body round-trips. Header bytes (and the layer count / palette count) get one context channel per field and, as
`u` / `a`, the same field of the previous layer / the one before it (name bytes: the same position in those names); palette entries use the previous entry as `a` and the one two entries back as `u`.
The mixer uses separate weight sets for header fields and for the four palette channels (14 sets in all: 0..8 pixels / plain, 9 header, 10..13 palette).

**The filters are undone for modelling.** The coder does not code the stored bytes of a row; it codes the real pixel values. For a byte at `col >= 1` of a row whose filter byte `f` is 1..4,
`pred` is `a` (sub), `u` (up), `floor((a + u) / 2)` (average) or `paeth(a, u, ul)` (Paeth); any other `f`, the filter byte itself and every byte outside regions have `pred = 0`. The encoder codes
`symbol = (stored + pred) mod 256`; the decoder decodes `symbol` and stores `(symbol - pred) mod 256`. (`a`, `u`, `ul` are modelled values, i.e. already unfiltered.) So any body is lossless, whatever the filter bytes say.

Per body byte, with `c1`, `c2` the previous two modelled bytes, `col` / `row` the position inside the current region (`col = 0` is the filter byte) and, inside a region,
`chan = 0` for the filter byte, else `(col - 1) mod bpp + 1` (outside regions `chan = 0`): `u` = the byte one `stride` above (0 in the first row), `a` = `bpp` bytes to the left
(0 when `col <= bpp`), `ul` = above-left (`u` position minus `bpp`, 0 unless `row >= 1` and `col > bpp`), `un` = above-right (`u` position plus `bpp`, 0 unless `row >= 1`,
`col >= 1` and `col + bpp <= stride - 1`), `pc` = the byte before `a` (0 unless `col > bpp` and `chan > 1`), `pcu` = the byte before `u` (0 unless `row >= 1` and `chan > 1`); all are 0 outside regions.
Derived: `grad = clamp(a + u - ul, 0, 255)`, `paeth` = Paeth of (`a`, `u`, `ul`) (ties prefer `a`, then `u`), `inter = clamp(a + c1 - pc, 0, 255)`, `inter2 = clamp(u + c1 - pcu, 0, 255)`.
Nine context models give a table slot for the byte:

| model | context value | table |
|---|---|---|
| 1 | `c1 + 256 * chan` | direct, 2304 slots |
| 2 | `c1 + 256 * c2` | hashed |
| 3 | `c1 + 256 * u + 65536 * chan` | hashed |
| 4 | `ul + 256 * u + 65536 * un` | hashed |
| 5 | `a + 256 * u + 65536 * ul` | hashed |
| 6 | `inter2 + 256 * chan` | hashed |
| 7 | `grad + 256 * chan` | hashed |
| 8 | `inter + 256 * chan` | hashed |
| 9 | `paeth + 256 * chan` | hashed |

Hashed slot = `floor(value * 2654435 / 1024) mod 2^(tb - 8)` with `tb = clamp(ceil(log2(rawSize)) + 4, 16, 22)`. Every slot has 256 nodes (one per partial byte `c0` = 1..255, a leading 1 followed by
the bits seen so far); a node is a u32 `(p22 xor 2^21) * 1024 + count`, p22 = P(bit = 1) in 2^-22 (a zeroed table = p 1/2, count 0). Prediction = `stretch(p22 / 1024)`; after the
bit: `p22 += floor((bit * 2^22 - p22) * floor(131072 / (2 * count + 3)) / 65536)` and `count` grows up to 255. `stretch` is the inverse of `squash` (lpaq1's 33-knot table), see `ac.luau`.

A match model keeps `hash -> position` of the last 5 modelled bytes (hash = `floor(((b0 + 256 b1 + 65536 b2) * 2654435 + (b3 + 256 b4) * 7919) / 256) mod 2^mtb`, `mtb = clamp(ceil(log2(rawSize)) + 1, 12, 22)`).
When the bytes since the last mismatch did not continue a match it looks the hash up, checks up to 32 bytes backwards and, if at least 1 matches, predicts the byte that followed. While the
bits already coded agree with that byte it gives `+-stretch(p)` of a counter chosen by the match length (bucket `len` below 16, else `min(16 + (len - 16) / 16, 31)`; counter limit 255), else 0.

The 11 inputs (9 models, match, a constant 256) are mixed with weights chosen by `(match state 0..2, chan, c0)` (initial weight 10000 in 16.16 fixed point; 14 sets of 256 per match state):
`p = squash(floor(sum(w * st) / 65536))` clamped to 1..4095, then `w += floor((st * (bit * 4096 - p) * learn + 32768) / 65536)` with `learn = 40 + floor(200000 / (pos + 5000))` (it starts high so that small bodies learn quickly).
The coder is the carry-less 32-bit binary coder of lpaq: `xmid = x1 + floor((x2 - x1) / 4096) * p`; bit 1 -> `x2 = xmid`, else `x1 = xmid + 1`; while the top bytes of `x1` and `x2` are equal the byte is output and both shift left.
At the end one byte `(x1 >> 24) + 1` is written (nothing if `x1` is 0), then zero bytes at the end of the stream are dropped.

## Not in version 1

Mip levels, animation tables, ICC profiles, per-channel (instead of per-pixel) depths. The version byte is there so they can be added.

## Other tools

`paintdotnet/BobFileType/` reads and writes this format in Paint.NET 5.2 (layers, names, opacity, visibility, blend modes 0-4).
