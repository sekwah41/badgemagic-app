# Multi-badge animation JSON

Choose **Multi-badge animations → Import animation JSON** and select a UTF-8 `.json` file. Import replaces the current group draft after confirmation. A version 1 document has this shape:

```json
{
  "format": "badgemagic-group-animation",
  "version": 1,
  "panels": 2,
  "layout": "vertical",
  "frameMs": 200,
  "frames": ["<968 binary digits>"]
}
```

`panels` is 2, 3 or 4; `layout` is `vertical` or `horizontal`; `frameMs` is an integer from 20 to 10000. Each nonempty `frames` entry is a string of `0` and `1` pixels in row-major order, with exactly `44 × 11 × panels` digits. `1` is lit. Horizontal layouts arrange panels left to right; vertical layouts arrange them top to bottom. Physical gaps are not represented in the frame. The example placeholder must be replaced with actual digits. Existing saved-draft JSON with the same fields and no `format` or `version` is also accepted.

Use Stream live for coordinated playback with compatible firmware. Save to badges is limited to 32 frames; stored playback runs independently and may drift. Frame rate is shared by the whole sequence and Bluetooth throughput may limit live speed.
