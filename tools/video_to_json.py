#!/usr/bin/env python3
"""Convert video into Badge Magic group-animation JSON.

The exporter keeps the source frame rate up to 50 fps and downsamples faster
video so each output frame is at least 20 ms. Frames are resized to cover the
badge group, centre-cropped, and converted to grayscale brightness levels.

Example:
    python3 tools/video_to_json.py --bit 3 --video demo.mp4 --badges 3 \
        --layout horizontal --fit-size
"""

import argparse
from fractions import Fraction
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


WIDTH = 44
PANEL_HEIGHT = 11
GAP = 4
MAX_FPS = 50
MIN_FRAME_MS = 20
CONTRAST = 1.5
BRIGHTNESS = -0.10
DEFAULT_CAPACITY_BYTES = 0x38000  # Current WCH two-key target: 224 KiB.
HEADER_BYTES = 20
PLANE_BYTES = 61
CHECKPOINT_INTERVAL = 16
MAX_TIMELINE_FRAMES = 65535


def source_frame_rate(video, ffprobe):
    result = subprocess.run(
        [ffprobe, "-v", "error", "-select_streams", "v:0",
         "-show_entries", "stream=avg_frame_rate,r_frame_rate", "-of", "json",
         str(video)],
        check=True, capture_output=True, text=True,
    )
    streams = json.loads(result.stdout).get("streams", [])
    if not streams:
        raise ValueError("The video contains no video stream")
    stream = streams[0]
    for key in ("avg_frame_rate", "r_frame_rate"):
        try:
            rate = float(Fraction(stream.get(key, "0/0")))
        except (ValueError, ZeroDivisionError):
            continue
        if rate > 0:
            return rate
    raise ValueError("Could not determine the video frame rate")


def video_duration(video, ffprobe):
    result = subprocess.run(
        [ffprobe, "-v", "error", "-show_entries", "format=duration",
         "-of", "default=noprint_wrappers=1:nokey=1", str(video)],
        check=True, capture_output=True, text=True,
    )
    try:
        duration = float(result.stdout.strip())
    except ValueError:
        return 0.0
    return max(0.0, duration)


def output_timing(source_fps):
    output_fps = min(source_fps, MAX_FPS)
    return output_fps, max(MIN_FRAME_MS, round(1000 / output_fps))


def frame_geometry(panels, layout):
    """Dimensions of the preview canvas, including physical badge gaps."""
    gaps = GAP * (panels - 1)
    if layout == "horizontal":
        return PANEL_HEIGHT, WIDTH * panels + gaps
    return PANEL_HEIGHT * panels + gaps, WIDTH


def video_filter(panels, layout, source_fps, contrast=CONTRAST,
                 brightness=BRIGHTNESS):
    rows, columns = frame_geometry(panels, layout)
    rate_filter = f"fps={MAX_FPS}," if source_fps > MAX_FPS else ""
    return (
        f"{rate_filter}scale=w='ceil(iw*sar)':h=ih,setsar=1,"
        f"scale={columns}:{rows}:force_original_aspect_ratio=increase:flags=lanczos,"
        f"crop={columns}:{rows},eq=contrast={contrast}:brightness={brightness},format=gray"
    )


def _xor_encoded_length(previous, current):
    changes = bytes(left ^ right for left, right in zip(previous, current))
    encoded_length = 0
    start = 0
    while start < len(changes):
        is_zero = changes[start] == 0
        end = start + 1
        while end < len(changes) and end - start < 128 and (changes[end] == 0) == is_zero:
            end += 1
        encoded_length += 1 + (0 if is_zero else end - start)
        start = end
    return encoded_length


class PanelStorageSizer:
    """Mirrors the app's BMI3 frame dictionary, XOR, and timeline size."""

    def __init__(self, color_depth):
        self.color_depth = color_depth
        self.frame_size = PLANE_BYTES * color_depth
        self.unique = []
        self.references = {}
        self.record_bytes = 0
        self.frame_count = 0

    def projected_size(self, packed):
        reference = self.references.get(packed)
        if reference is None:
            unique_count = len(self.unique) + 1
            if (unique_count - 1) % CHECKPOINT_INTERVAL == 0:
                record_length = self.frame_size
            else:
                delta_length = _xor_encoded_length(self.unique[-1], packed)
                record_length = min(delta_length, self.frame_size)
            record_bytes = self.record_bytes + record_length
        else:
            unique_count = len(self.unique)
            record_bytes = self.record_bytes
        raw_bytes = unique_count * self.frame_size
        xor_bytes = 4 * (unique_count + 1) + record_bytes
        frame_dictionary_bytes = xor_bytes if xor_bytes < raw_bytes else raw_bytes
        return HEADER_BYTES + 2 * (self.frame_count + 1) + frame_dictionary_bytes

    def add(self, packed):
        reference = self.references.get(packed)
        if reference is None:
            reference = len(self.unique)
            if reference % CHECKPOINT_INTERVAL == 0:
                record_length = self.frame_size
            else:
                record_length = min(
                    _xor_encoded_length(self.unique[-1], packed), self.frame_size
                )
            self.record_bytes += record_length
            self.references[packed] = reference
            self.unique.append(packed)
        self.frame_count += 1

    @property
    def storage_size(self):
        raw_bytes = len(self.unique) * self.frame_size
        xor_bytes = 4 * (len(self.unique) + 1) + self.record_bytes
        frame_dictionary_bytes = xor_bytes if xor_bytes < raw_bytes else raw_bytes
        return HEADER_BYTES + 2 * self.frame_count + frame_dictionary_bytes


def panel_frame_bytes(frame, panel, panels, layout, color_depth):
    rows, columns = frame_geometry(panels, layout)
    planes = bytearray(PLANE_BYTES * color_depth)
    for row in range(PANEL_HEIGHT):
        for column in range(WIDTH):
            if layout == "horizontal":
                source_column = panel * (WIDTH + GAP) + column
                source_index = row * columns + source_column
            else:
                source_row = panel * (PANEL_HEIGHT + GAP) + row
                source_index = source_row * columns + column
            level = ord(frame[source_index]) - ord("0")
            bit = row * WIDTH + column
            for plane in range(color_depth):
                if level & (1 << plane):
                    planes[plane * PLANE_BYTES + (bit >> 3)] |= 0x80 >> (bit & 7)
    return bytes(planes)


def compact_group_frame(frame, panels, layout):
    """Remove preview-only physical gaps for the app's packed JSON frames."""
    rows, columns = frame_geometry(panels, layout)
    if layout == "horizontal":
        return "".join(
            frame[row * columns + panel * (WIDTH + GAP):
                  row * columns + panel * (WIDTH + GAP) + WIDTH]
            for row in range(rows)
            for panel in range(panels)
        )
    return "".join(
        frame[row * columns:(row + 1) * columns]
        for panel in range(panels)
        for row in range(panel * (PANEL_HEIGHT + GAP),
                         panel * (PANEL_HEIGHT + GAP) + PANEL_HEIGHT)
    )


def convert(video, bit, badges, ffmpeg, ffprobe, *, layout="vertical",
            fit_size=False, capacity_bytes=DEFAULT_CAPACITY_BYTES,
            contrast=CONTRAST, brightness=BRIGHTNESS, output_path=None):
    video = Path(video)
    output = Path(output_path) if output_path else video.with_suffix(".json")
    if output.resolve() == video.resolve():
        raise ValueError("The output JSON must not overwrite the source video")
    if layout not in ("horizontal", "vertical"):
        raise ValueError("Layout must be horizontal or vertical")
    if not 1 <= bit <= 3 or badges not in (2, 3, 4):
        raise ValueError("Bit depth must be 1-3 and badge count must be 2-4")
    if capacity_bytes < HEADER_BYTES + 2 + PLANE_BYTES * bit:
        raise ValueError("The selected storage capacity is too small for one frame")

    source_fps = source_frame_rate(video, ffprobe)
    output_fps, frame_ms = output_timing(source_fps)
    rows, columns = frame_geometry(badges, layout)
    filters = video_filter(badges, layout, source_fps, contrast, brightness)
    command = [
        ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-i", str(video),
        "-map", "0:v:0", "-an", "-sn", "-dn", "-vf", filters,
        "-fps_mode", "passthrough", "-f", "rawvideo", "-pix_fmt", "gray", "pipe:1",
    ]
    maximum = (1 << bit) - 1
    levels = bytes(ord("0") + (value * maximum + 127) // 255 for value in range(256))
    metadata = {
        "format": "badgemagic-group-animation",
        "version": 1,
        "panels": badges,
        "layout": layout,
        "frameMs": frame_ms,
        "colorDepth": bit,
    }
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = None
    count = 0
    truncated = False
    sizers = [PanelStorageSizer(bit) for _ in range(badges)]
    try:
        with tempfile.TemporaryFile() as errors:
            with tempfile.NamedTemporaryFile(
                mode="w", encoding="utf-8", dir=output.parent,
                prefix=f".{output.stem}-", suffix=".tmp", delete=False,
            ) as destination:
                temporary = Path(destination.name)
                destination.write(json.dumps(metadata, separators=(",", ":"))[:-1])
                destination.write(',"frames":[')
                with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=errors) as process:
                    try:
                        frame_bytes = columns * rows
                        while True:
                            frame = bytearray()
                            while len(frame) < frame_bytes:
                                chunk = process.stdout.read(frame_bytes - len(frame))
                                if not chunk:
                                    break
                                frame.extend(chunk)
                            if not frame:
                                break
                            if len(frame) != frame_bytes:
                                raise ValueError("FFmpeg returned an incomplete video frame")
                            pixels = bytes(frame).translate(levels).decode("ascii")
                            packed = [
                                panel_frame_bytes(pixels, panel, badges, layout, bit)
                                for panel in range(badges)
                            ]
                            projected = [
                                sizer.projected_size(panel_frame)
                                for sizer, panel_frame in zip(sizers, packed)
                            ]
                            if count >= MAX_TIMELINE_FRAMES:
                                if not fit_size:
                                    raise ValueError(
                                        f"The badge format supports at most {MAX_TIMELINE_FRAMES} frames; "
                                        "use --fit-size to truncate safely"
                                    )
                                truncated = True
                                process.kill()
                                break
                            if fit_size and max(projected) > capacity_bytes:
                                truncated = True
                                process.kill()
                                break
                            for sizer, panel_frame in zip(sizers, packed):
                                sizer.add(panel_frame)
                            if count:
                                destination.write(",")
                            destination.write(json.dumps(
                                compact_group_frame(pixels, badges, layout)))
                            count += 1
                        returncode = process.wait()
                        if returncode and not truncated:
                            errors.seek(0)
                            detail = errors.read().decode("utf-8", errors="replace").strip()
                            raise ValueError(f"FFmpeg failed with exit code {returncode}\n{detail}")
                    finally:
                        process.stdout.close()
                        if process.poll() is None:
                            process.kill()
                            process.wait()
                if count == 0:
                    raise ValueError("No frame fits the selected badge storage capacity")
                destination.write("]}\n")
            os.replace(temporary, output)
            temporary = None
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)

    estimated_sizes = [sizer.storage_size for sizer in sizers]
    return {
        "output": output,
        "frames": count,
        "source_fps": source_fps,
        "output_fps": output_fps,
        "frame_ms": frame_ms,
        "estimated_sizes": estimated_sizes,
        "capacity_bytes": capacity_bytes,
        "truncated": truncated,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--bit", type=int, choices=(1, 2, 3), required=True,
                        help="brightness depth, giving 2, 4 or 8 levels")
    parser.add_argument("--video", type=Path, required=True, help="input video path")
    parser.add_argument("--badges", type=int, choices=(2, 3, 4), required=True,
                        help="number of badges in the group")
    parser.add_argument("--layout", choices=("horizontal", "vertical"), default="vertical",
                        help="panel arrangement (default: vertical)")
    parser.add_argument("--fit-size", action="store_true",
                        help="truncate at the last frame that fits the selected capacity")
    parser.add_argument("--capacity-kib", type=float, default=DEFAULT_CAPACITY_BYTES / 1024,
                        help="estimated capacity per badge in KiB (default: 224)")
    parser.add_argument("--contrast", type=float, default=CONTRAST,
                        help=f"grayscale contrast (default: {CONTRAST})")
    parser.add_argument("--brightness", type=float, default=BRIGHTNESS,
                        help=f"grayscale brightness from -1 to 1 (default: {BRIGHTNESS})")
    args = parser.parse_args()
    if args.capacity_kib <= 0 or not -1 <= args.brightness <= 1 or args.contrast <= 0:
        parser.error("capacity and contrast must be positive; brightness must be -1 to 1")
    video = args.video.expanduser().resolve()
    if not video.is_file():
        parser.error(f"Video file does not exist: {video}")
    ffmpeg = shutil.which("ffmpeg")
    ffprobe = shutil.which("ffprobe")
    if ffmpeg is None or ffprobe is None:
        parser.error("FFmpeg and FFprobe are required. Install them with 'brew install ffmpeg' on macOS.")
    try:
        result = convert(
            video, args.bit, args.badges, ffmpeg, ffprobe,
            layout=args.layout, fit_size=args.fit_size,
            capacity_bytes=round(args.capacity_kib * 1024),
            contrast=args.contrast, brightness=args.brightness,
        )
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"Conversion failed: {error}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("Conversion cancelled", file=sys.stderr)
        return 130
    sizes = ", ".join(f"panel {i + 1}: {size / 1024:.1f} KiB"
                       for i, size in enumerate(result["estimated_sizes"]))
    print(f"Saved {result['output']}\n{result['frames']} frames, "
          f"{result['frames'] * result['frame_ms'] / 1000:g} seconds, "
          f"{args.bit}-bit, {args.badges} badges {args.layout}, "
          f"{result['source_fps']:g} source fps, {result['output_fps']:g} output fps, "
          f"{result['frame_ms']} ms per frame")
    print(f"Estimated badge storage: {sizes} (capacity {args.capacity_kib:g} KiB)")
    if result["truncated"]:
        print("Stopped before the next frame would exceed the selected capacity or frame limit.")
    if not args.fit_size and max(result["estimated_sizes"]) > result["capacity_bytes"]:
        print("Warning: estimated storage exceeds the selected capacity; use --fit-size to truncate.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
