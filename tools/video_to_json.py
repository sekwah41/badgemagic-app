#!/usr/bin/env python3
"""Convert video to Badge Magic JSON for vertically stacked 44 × 11 badges.

Requires ffmpeg on PATH. The image is scaled to cover the physical stack and
centre-cropped, preserving its aspect ratio. Four-pixel gaps are omitted from
the exported pixels. Output is written beside the video with a .json suffix. Every source frame is
retained at the source frame rate, up to 50 fps. Faster video is downsampled
to 50 fps so no output frame is shorter than 20 ms.

Example:
    python3 tools/video_to_json.py --bit 3 --video demo.mp4 --badges 4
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


def source_frame_rate(video, ffprobe):
    result = subprocess.run(
        [ffprobe, "-v", "error", "-select_streams", "v:0",
         "-show_entries", "stream=avg_frame_rate,r_frame_rate",
         "-of", "json", str(video)],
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


def convert(video, bit, badges, ffmpeg, ffprobe):
    output = video.with_suffix(".json")
    if output == video:
        raise ValueError("The source video must have a suffix other than .json")
    source_fps = source_frame_rate(video, ffprobe)
    output_fps = min(source_fps, MAX_FPS)
    frame_ms = max(MIN_FRAME_MS, round(1000 / output_fps))
    height = badges * PANEL_HEIGHT + (badges - 1) * GAP
    # Keep all decoded source frames below the cap. Downsample only when the
    # source rate would make frames shorter than the badge's 20 ms minimum.
    rate_filter = f"fps={MAX_FPS}," if source_fps > MAX_FPS else ""
    # square pixels, aspect-preserving cover, then centre crop. Scale uses
    # display aspect ratio so anamorphic videos also keep their proportions.
    filters = (
        f"{rate_filter}scale=w='ceil(iw*sar)':h=ih,setsar=1,"
        f"scale={WIDTH}:{height}:force_original_aspect_ratio=increase:flags=lanczos,"
        f"crop={WIDTH}:{height},format=gray"
    )
    command = [
        ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin",
        "-i", str(video), "-map", "0:v:0", "-an", "-sn", "-dn",
        "-vf", filters, "-fps_mode", "passthrough",
        "-f", "rawvideo", "-pix_fmt", "gray", "pipe:1",
    ]
    maximum = (1 << bit) - 1
    levels = bytes(ord("0") + (value * maximum + 127) // 255 for value in range(256))
    metadata = {
        "format": "badgemagic-group-animation",
        "version": 1,
        "panels": badges,
        "layout": "vertical",
        "frameMs": frame_ms,
        "colorDepth": bit,
    }
    temporary = None
    count = 0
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
                        frame_bytes = WIDTH * height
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
                            pixels = b"".join(
                                frame[top:top + WIDTH * PANEL_HEIGHT]
                                for top in (
                                    panel * WIDTH * (PANEL_HEIGHT + GAP)
                                    for panel in range(badges)
                                )
                            ).translate(levels).decode("ascii")
                            if count:
                                destination.write(",")
                            destination.write(json.dumps(pixels))
                            count += 1
                        returncode = process.wait()
                        if returncode:
                            errors.seek(0)
                            detail = errors.read().decode("utf-8", errors="replace").strip()
                            raise ValueError(f"FFmpeg failed with exit code {returncode}\n{detail}")
                    finally:
                        process.stdout.close()
                        if process.poll() is None:
                            process.kill()
                            process.wait()
                if count == 0:
                    raise ValueError("The video contains no decodable frames")
                destination.write("]}\n")
            os.replace(temporary, output)
            temporary = None
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)
    return output, count, source_fps, output_fps, frame_ms


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--bit", type=int, choices=(1, 2, 3), required=True,
                        help="brightness depth, giving 2, 4 or 8 levels")
    parser.add_argument("--video", type=Path, required=True, help="input video path")
    parser.add_argument("--badges", type=int, choices=(2, 3, 4), required=True,
                        help="number of vertically stacked badges")
    args = parser.parse_args()
    video = args.video.expanduser().resolve()
    if not video.is_file():
        parser.error(f"Video file does not exist: {video}")
    ffmpeg = shutil.which("ffmpeg")
    ffprobe = shutil.which("ffprobe")
    if ffmpeg is None or ffprobe is None:
        parser.error("FFmpeg and FFprobe are required. Install them with 'brew install ffmpeg' on macOS.")
    try:
        output, count, source_fps, output_fps, frame_ms = convert(
            video, args.bit, args.badges, ffmpeg, ffprobe
        )
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"Conversion failed: {error}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("Conversion cancelled", file=sys.stderr)
        return 130
    print(f"Saved {output}\n{count} frames, {count * frame_ms / 1000:g} seconds, "
          f"{args.bit}-bit, {args.badges} vertical badges, "
          f"{source_fps:g} source fps, {output_fps:g} output fps, {frame_ms} ms per frame")
    print("The app calculates compressed storage size before upload.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
