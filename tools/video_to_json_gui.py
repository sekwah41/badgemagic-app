#!/usr/bin/env python3
"""Local graphical front end for video_to_json.py."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

import video_to_json as exporter


def find_binary(name):
    binary = shutil.which(name)
    if binary:
        return binary
    for candidate in (Path('/opt/homebrew/bin') / name,
                      Path('/usr/local/bin') / name):
        if candidate.is_file():
            return str(candidate)
    return None


class VideoExporterApp:
    def __init__(self, root):
        self.root = root
        self.root.title('Badge Magic Video Exporter')
        self.root.minsize(740, 650)
        self.ffmpeg = find_binary('ffmpeg')
        self.ffprobe = find_binary('ffprobe')
        self.video = None
        self.duration = 1.0
        self.source_fps = exporter.MAX_FPS
        self.playing = False
        self.play_job = None
        self.cache_path = None
        self.cache_options = None
        self.preview_job = None
        self.busy = False

        self.path_var = tk.StringVar()
        self.badges_var = tk.IntVar(value=3)
        self.layout_var = tk.StringVar(value='horizontal')
        self.depth_var = tk.IntVar(value=3)
        self.fit_var = tk.BooleanVar(value=True)
        self.capacity_var = tk.DoubleVar(value=exporter.DEFAULT_CAPACITY_BYTES / 1024)
        self.contrast_var = tk.DoubleVar(value=exporter.CONTRAST)
        self.brightness_var = tk.DoubleVar(value=exporter.BRIGHTNESS)
        self.time_var = tk.DoubleVar(value=0.0)
        self.time_label_var = tk.StringVar(value='0.0 s')
        self.size_var = tk.StringVar(value='Choose a video, then estimate its badge storage.')
        self.status_var = tk.StringVar(value='')

        self._build_ui()
        if not self.ffmpeg or not self.ffprobe:
            messagebox.showerror(
                'FFmpeg required',
                'Install FFmpeg and FFprobe, then reopen the exporter.\n\n'
                'On macOS: brew install ffmpeg',
            )
        self.root.protocol('WM_DELETE_WINDOW', self._close)

    def _build_ui(self):
        outer = ttk.Frame(self.root, padding=12)
        outer.pack(fill='both', expand=True)

        file_row = ttk.Frame(outer)
        file_row.pack(fill='x')
        ttk.Label(file_row, text='Video file').pack(side='left')
        ttk.Entry(file_row, textvariable=self.path_var, state='readonly').pack(
            side='left', fill='x', expand=True, padx=8)
        ttk.Button(file_row, text='Choose file…', command=self._choose_video).pack(side='right')

        options = ttk.LabelFrame(outer, text='Export options', padding=10)
        options.pack(fill='x', pady=(10, 8))
        ttk.Label(options, text='Badges').grid(row=0, column=0, sticky='w')
        ttk.Spinbox(options, from_=2, to=4, textvariable=self.badges_var,
                    width=5, command=self._schedule_preview).grid(row=0, column=1, sticky='w', padx=(6, 18))
        ttk.Label(options, text='Arrangement').grid(row=0, column=2, sticky='w')
        layout = ttk.Combobox(options, textvariable=self.layout_var,
                              values=('horizontal', 'vertical'), state='readonly', width=13)
        layout.grid(row=0, column=3, sticky='w', padx=(6, 18))
        ttk.Label(options, text='Bit depth').grid(row=0, column=4, sticky='w')
        depth = ttk.Combobox(options, textvariable=self.depth_var,
                             values=(1, 2, 3), state='readonly', width=5)
        depth.grid(row=0, column=5, sticky='w', padx=(6, 0))

        ttk.Checkbutton(options, text='Stop before exceeding capacity', variable=self.fit_var,
                        command=self._options_changed).grid(row=1, column=0, columnspan=3,
                                                            sticky='w', pady=(10, 0))
        ttk.Label(options, text='Capacity per badge (KiB)').grid(row=1, column=3, sticky='e', pady=(10, 0))
        ttk.Spinbox(options, from_=1, to=1024, increment=8, textvariable=self.capacity_var,
                    width=8, command=self._options_changed).grid(row=1, column=4, columnspan=2,
                                                                  sticky='w', padx=(6, 0), pady=(10, 0))
        ttk.Label(options, text='Contrast').grid(row=2, column=0, sticky='w', pady=(10, 0))
        contrast = ttk.Scale(options, from_=0.6, to=2.5, variable=self.contrast_var,
                             command=lambda _value: self._options_changed())
        contrast.grid(row=2, column=1, columnspan=2, sticky='ew', padx=(6, 18), pady=(10, 0))
        ttk.Label(options, text='Brightness').grid(row=2, column=3, sticky='e', pady=(10, 0))
        brightness = ttk.Scale(options, from_=-0.4, to=0.2, variable=self.brightness_var,
                               command=lambda _value: self._options_changed())
        brightness.grid(row=2, column=4, columnspan=2, sticky='ew', padx=(6, 0), pady=(10, 0))
        options.columnconfigure(2, weight=1)
        options.columnconfigure(5, weight=1)
        layout.bind('<<ComboboxSelected>>', lambda _event: self._options_changed())
        depth.bind('<<ComboboxSelected>>', lambda _event: self._options_changed())

        preview_frame = ttk.LabelFrame(outer, text='Preview', padding=8)
        preview_frame.pack(fill='both', expand=True)
        preview_tools = ttk.Frame(preview_frame)
        preview_tools.pack(fill='x')
        self.play_button = ttk.Button(preview_tools, text='Play', command=self._toggle_play)
        self.play_button.pack(side='left', padx=(0, 10))
        ttk.Label(preview_tools, text='Video time').pack(side='left')
        self.time_slider = ttk.Scale(preview_tools, from_=0, to=1, variable=self.time_var,
                                     command=self._time_changed)
        self.time_slider.pack(side='left', fill='x', expand=True, padx=8)
        ttk.Label(preview_tools, textvariable=self.time_label_var, width=7).pack(side='right')
        self.canvas = tk.Canvas(preview_frame, height=190, background='#252525',
                                highlightthickness=0)
        self.canvas.pack(fill='both', expand=True, pady=(8, 0))
        self.canvas.bind('<Configure>', lambda _event: self._schedule_preview())

        ttk.Label(outer, textvariable=self.size_var, wraplength=700).pack(fill='x', pady=(10, 0))
        ttk.Label(outer, textvariable=self.status_var, foreground='#555').pack(fill='x', pady=(4, 0))
        self.progress = ttk.Progressbar(outer, mode='indeterminate')
        self.progress.pack(fill='x', pady=(4, 0))
        buttons = ttk.Frame(outer)
        buttons.pack(fill='x', pady=(10, 0))
        self.estimate_button = ttk.Button(buttons, text='Estimate size', command=self._estimate)
        self.estimate_button.pack(side='left')
        self.export_button = ttk.Button(buttons, text='Export JSON…', command=self._export)
        self.export_button.pack(side='right')
        ttk.Label(outer, text='The preview shows one frame after resize, crop, grayscale, and brightness quantization.',
                  wraplength=700).pack(fill='x', pady=(6, 0))

    def _choose_video(self):
        selected = filedialog.askopenfilename(
            title='Choose a video',
            filetypes=[('Video files', '*.mp4 *.mov *.m4v *.avi *.mkv *.webm'),
                       ('All files', '*')],
        )
        if not selected:
            return
        self.video = Path(selected)
        self.path_var.set(str(self.video))
        self.size_var.set('Preview ready. Select Estimate size to simulate badge storage.')
        self._clear_cache()
        try:
            self.duration = max(0.1, exporter.video_duration(self.video, self.ffprobe))
            self.source_fps = min(
                exporter.MAX_FPS, exporter.source_frame_rate(self.video, self.ffprobe))
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            self.duration = 1.0
            self.source_fps = exporter.MAX_FPS
            messagebox.showerror('Could not read video', str(error))
        self.time_slider.configure(to=self.duration)
        self.time_var.set(0.0)
        self._schedule_preview()

    def _options(self):
        return (
            str(self.video), self.badges_var.get(), self.layout_var.get(),
            self.depth_var.get(), self.fit_var.get(), round(self.capacity_var.get() * 1024),
            round(self.contrast_var.get(), 3), round(self.brightness_var.get(), 3),
        )

    def _options_changed(self):
        self._clear_cache()
        self._schedule_preview()

    def _time_changed(self, value):
        self.time_label_var.set(f'{float(value):.1f} s')
        self._schedule_preview()

    def _toggle_play(self):
        self.playing = not self.playing
        self.play_button.configure(text='Pause' if self.playing else 'Play')
        if self.playing:
            if self.time_var.get() >= self.duration:
                self.time_var.set(0.0)
            self._play_tick()
        elif self.play_job:
            self.root.after_cancel(self.play_job)
            self.play_job = None

    def _play_tick(self):
        if not self.playing:
            return
        next_time = self.time_var.get() + 1.0 / self.source_fps
        if next_time >= self.duration:
            next_time = 0.0
        self.time_var.set(next_time)
        self.time_label_var.set(f'{next_time:.1f} s')
        self._render_preview()
        self.play_job = self.root.after(
            max(exporter.MIN_FRAME_MS, round(1000 / self.source_fps)), self._play_tick)

    def _schedule_preview(self):
        if not self.video or self.busy:
            return
        if self.preview_job:
            self.root.after_cancel(self.preview_job)
        self.preview_job = self.root.after(250, self._render_preview)

    def _render_preview(self):
        self.preview_job = None
        if not self.video or not self.ffmpeg:
            return
        try:
            depth = self.depth_var.get()
            badges = self.badges_var.get()
            layout = self.layout_var.get()
            source_fps = exporter.source_frame_rate(self.video, self.ffprobe)
            rows, columns = exporter.frame_geometry(badges, layout)
            filters = exporter.video_filter(
                badges, layout, source_fps,
                self.contrast_var.get(), self.brightness_var.get())
            command = [
                self.ffmpeg, '-hide_banner', '-loglevel', 'error', '-nostdin',
                '-ss', f'{self.time_var.get():.3f}', '-i', str(self.video),
                '-map', '0:v:0', '-frames:v', '1', '-vf', filters,
                '-f', 'rawvideo', '-pix_fmt', 'gray', 'pipe:1',
            ]
            result = subprocess.run(command, check=True, capture_output=True, timeout=20)
            pixels = bytearray(result.stdout)
            if len(pixels) != rows * columns:
                raise ValueError('FFmpeg returned an incomplete preview frame')
            # The four-pixel spaces represent the physical gaps between badges.
            # Keep them black in the preview; conversion skips them per panel.
            if layout == 'horizontal':
                for panel in range(badges - 1):
                    start = (panel + 1) * exporter.WIDTH + panel * exporter.GAP
                    for row in range(rows):
                        offset = row * columns + start
                        pixels[offset:offset + exporter.GAP] = bytes(exporter.GAP)
            else:
                for panel in range(badges - 1):
                    start = (panel + 1) * exporter.PANEL_HEIGHT + panel * exporter.GAP
                    for row in range(start, start + exporter.GAP):
                        offset = row * columns
                        pixels[offset:offset + columns] = bytes(columns)
            maximum = (1 << depth) - 1
            scale = max(1, min(8,
                (self.canvas.winfo_width() - 24) // columns,
                (self.canvas.winfo_height() - 24) // rows))
            self.canvas.delete('all')
            for row in range(rows):
                for column in range(columns):
                    level = (pixels[row * columns + column] * maximum + 127) // 255
                    shade = round(level * 255 / maximum)
                    color = f'#{shade:02x}{shade:02x}{shade:02x}'
                    x0, y0 = column * scale, row * scale
                    self.canvas.create_rectangle(
                        x0, y0, x0 + scale, y0 + scale,
                        fill=color, outline=color,
                    )
            if layout == 'horizontal':
                for panel in range(1, badges):
                    x = (panel * exporter.WIDTH + (panel - 1) * exporter.GAP
                         + exporter.GAP // 2) * scale
                    self.canvas.create_line(x, 0, x, rows * scale, fill='#cf3a34', width=2)
            else:
                for panel in range(1, badges):
                    y = (panel * exporter.PANEL_HEIGHT + (panel - 1) * exporter.GAP
                         + exporter.GAP // 2) * scale
                    self.canvas.create_line(0, y, columns * scale, y, fill='#cf3a34', width=2)
            self.canvas.configure(scrollregion=(0, 0, columns * scale, rows * scale))
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            self.status_var.set(f'Preview unavailable: {error}')

    def _convert_to(self, output_path, options):
        video, badges, layout, depth, fit_size, capacity, contrast, brightness = options
        return exporter.convert(
            video, depth, badges, self.ffmpeg, self.ffprobe,
            layout=layout, fit_size=fit_size, capacity_bytes=capacity,
            contrast=contrast, brightness=brightness, output_path=output_path,
        )

    def _estimate(self):
        if not self._ready():
            return
        options = self._options()
        self._set_busy(True, 'Estimating size from video frames…')

        def worker():
            temporary = None
            try:
                fd, name = tempfile.mkstemp(prefix='badgemagic-estimate-', suffix='.json')
                os.close(fd)
                os.unlink(name)
                temporary = Path(name)
                result = self._convert_to(temporary, options)
                self.root.after(0, lambda: self._estimate_done(result, temporary, options))
            except Exception as error:
                if temporary:
                    temporary.unlink(missing_ok=True)
                self.root.after(0, lambda error=error: self._failed(error))

        threading.Thread(target=worker, daemon=True).start()

    def _estimate_done(self, result, temporary, options):
        self._clear_cache()
        self.cache_path = temporary
        self.cache_options = options
        self._show_result(result, 'Estimate complete. Export uses this converted result.')
        self._set_busy(False)

    def _export(self):
        if not self._ready():
            return
        default = self.video.with_suffix('.json').name
        destination = filedialog.asksaveasfilename(
            title='Save Badge Magic animation JSON', initialfile=default,
            defaultextension='.json', filetypes=[('JSON files', '*.json')],
        )
        if not destination:
            return
        options = self._options()
        self._set_busy(True, 'Converting video…')

        def worker():
            try:
                if self.cache_path and self.cache_options == options:
                    result = {
                        'output': Path(destination),
                        'frames': self.cache_result_frames,
                        'source_fps': self.cache_result_source_fps,
                        'output_fps': self.cache_result_output_fps,
                        'frame_ms': self.cache_result_frame_ms,
                        'estimated_sizes': self.cache_result_sizes,
                        'capacity_bytes': options[5],
                        'truncated': self.cache_result_truncated,
                    }
                    shutil.move(str(self.cache_path), destination)
                    self.cache_path = None
                else:
                    result = self._convert_to(destination, options)
                self.root.after(0, lambda: self._export_done(result))
            except Exception as error:
                self.root.after(0, lambda error=error: self._failed(error))

        threading.Thread(target=worker, daemon=True).start()

    def _show_result(self, result, status):
        self.cache_result_frames = result['frames']
        self.cache_result_source_fps = result['source_fps']
        self.cache_result_output_fps = result['output_fps']
        self.cache_result_frame_ms = result['frame_ms']
        self.cache_result_sizes = result['estimated_sizes']
        self.cache_result_truncated = result['truncated']
        panel_sizes = ', '.join(
            f'badge {index + 1}: {size / 1024:.1f} KiB'
            for index, size in enumerate(result['estimated_sizes'])
        )
        warning = ' · stopped at capacity' if result['truncated'] else ''
        self.size_var.set(
            f"Estimated indexed storage: {panel_sizes} · "
            f"{result['frames']} frames at {result['frame_ms']} ms/frame{warning}"
        )
        self.status_var.set(status)

    def _export_done(self, result):
        self._show_result(result, f"Saved {result['output']}")
        self._set_busy(False)

    def _failed(self, error):
        self._set_busy(False)
        self.status_var.set(f'Conversion failed: {error}')
        messagebox.showerror('Video export failed', str(error))

    def _ready(self):
        if self.busy:
            return False
        if not self.video:
            messagebox.showinfo('Choose a video', 'Choose a video file first.')
            return False
        if not self.ffmpeg or not self.ffprobe:
            messagebox.showerror('FFmpeg required', 'Install FFmpeg and FFprobe first.')
            return False
        return True

    def _set_busy(self, busy, message=''):
        self.busy = busy
        self.status_var.set(message)
        state = 'disabled' if busy else 'normal'
        self.estimate_button.configure(state=state)
        self.export_button.configure(state=state)
        if busy:
            self.progress.start(12)
            self.root.configure(cursor='watch')
        else:
            self.progress.stop()
            self.root.configure(cursor='')

    def _clear_cache(self):
        if self.cache_path:
            self.cache_path.unlink(missing_ok=True)
        self.cache_path = None
        self.cache_options = None

    def _close(self):
        self.playing = False
        if self.play_job:
            self.root.after_cancel(self.play_job)
            self.play_job = None
        self._clear_cache()
        self.root.destroy()


def main():
    root = tk.Tk()
    VideoExporterApp(root)
    root.mainloop()


if __name__ == '__main__':
    main()
