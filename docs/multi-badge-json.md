# Multi-badge animation JSON

Choose **Multi-badge animations → Import animation JSON** and select a UTF-8 `.json` file. Import replaces the current group draft after confirmation. A version 1 document has this shape:

```json
{
  "format": "badgemagic-group-animation",
  "version": 1,
  "panels": 2,
  "layout": "vertical",
  "frameMs": 200,
  "colorDepth": 3,
  "frames": ["<968 brightness digits>"]
}
```

`panels` is 2, 3 or 4. `layout` is `vertical` or `horizontal`. `frameMs`
is an integer from 20 to 10000. Horizontal layouts arrange panels left to
right. Vertical layouts arrange them top to bottom.

`colorDepth` is an optional integer from 1 to 3. It defaults to 1. Each frame
is a string of exactly `44 × 11 × panels` brightness digits in row-major
order. Use `0–1` for 1 bit, `0–3` for 2 bits or `0–7` for 3 bits. Zero is
off and the largest value is full brightness. Keep the physical gaps out of
the frame data. The example uses a placeholder for the pixel string.
Existing drafts without `format`, `version` or `colorDepth` still load.

The editor's **Colour depth** menu controls the saved format and its
**Drawing brightness** menu selects an ink level. The app checks encoded
size against each badge before uploading. Uncompressed unique frames use
61, 122 or 183 bytes. The exact length that fits depends on repeated images
and XOR compression. Saved 2- and 3-bit animations need BMI3 firmware. The
existing live streaming path uses 1-bit frames.
