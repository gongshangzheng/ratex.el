"""Exercise Neomacs TTY baseline layout through a real pseudoterminal."""

import errno
import fcntl
import os
from pathlib import Path
import pty
import re
import select
import shutil
import signal
import struct
import termios
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
BACKEND = ROOT / "backend/target/release/ratex-editor-backend"
PLACEHOLDER = "\U0010eeee"
MATRIX_LABELS = (("前一矩阵", "后一甲"), ("前二矩阵", "后二乙"), ("前三矩阵", "后三丙"))
PACKET = re.compile(rb"\x1b_G([^;\x1b]+)[;\x1b]")
SCREEN_LINE = re.compile(rb"[\r\n]|\x1b\[\d+;\d+H")
COLOR = re.compile(rb"\x1b\[38;2;(\d+);(\d+);(\d+)m")
REPLIES = {
    b"\x1b[>0c": b"\x1b[>1;1;0c",
    b"\x1b[c": b"\x1b[?62;4;6;22c",
}


def capture_session():
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(ROOT)
        os.environ.update(TERM="xterm-256color", TERM_PROGRAM="ghostty", COLORTERM="truecolor")
        os.execvp("neomacs", ["neomacs", "-Q", "-nw", "-L", "lisp", "-l", "test/ratex-tty-smoke.el"])

    def resize(columns):
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, columns, columns * 10, 480))

    data = bytearray()
    resize(80)
    resized = set()
    replied = set()
    deadline = time.monotonic() + 12
    try:
        while time.monotonic() < deadline:
            if not select.select([fd], [], [], max(0, deadline - time.monotonic()))[0]:
                break
            try:
                chunk = os.read(fd, 65536)
            except OSError as error:
                if error.errno == errno.EIO:
                    break
                raise
            if not chunk:
                break
            data.extend(chunk)
            for query, reply in REPLIES.items():
                if query not in replied and query in data:
                    os.write(fd, reply)
                    replied.add(query)
            for width in (38, 80):
                if width not in resized and f"RATEX-RESIZE:{width}:".encode() in data:
                    resize(width)
                    resized.add(width)
    finally:
        os.close(fd)
        child, status = os.waitpid(pid, os.WNOHANG)
        if child == 0:
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            _, status = os.waitpid(pid, 0)
    if b"RATEX-END:7:" not in data:
        raise AssertionError(f"Neomacs session incomplete ({status}): {bytes(data[-1800:])!r}")
    return bytes(data)


def placement_events(data):
    for packet in PACKET.findall(data):
        yield dict(part.split(b"=", 1) for part in packet.split(b",") if b"=" in part)


def screen_rows(screen):
    for line in SCREEN_LINE.split(screen):
        chunks = COLOR.split(line)
        cells = {}
        for red, green, blue, text in zip(chunks[1::4], chunks[2::4], chunks[3::4], chunks[4::4]):
            image_id = (int(red) << 16) | (int(green) << 8) | int(blue)
            payload = text.split(b"\x1b", 1)[0].decode("utf-8", "replace")
            marks = re.findall(PLACEHOLDER + r"(.{2})", payload)
            if marks:
                cells.setdefault(image_id, set()).update(mark[0] for mark in marks)
        yield line, cells


@unittest.skipUnless(shutil.which("neomacs") and shutil.which("rsvg-convert") and BACKEND.is_file(),
                     "requires Neomacs, rsvg-convert and a built release backend")
class TTYBaselineSmokeTest(unittest.TestCase):
    def test_wrapped_matrices_resize_edit_and_cleanup(self):
        data = capture_session()
        previous = 0
        frames = {}
        live = {}
        for phase in range(1, 8):
            marker = f"RATEX-SCREEN:{phase}:".encode()
            start = data.index(marker, previous)
            stop = data.index(f"RATEX-END:{phase}:".encode(), start)
            for event in placement_events(data[previous:start]):
                if event.get(b"a") == b"T":
                    live[int(event[b"i"])] = int(event[b"r"])
                elif event.get(b"a") == b"d" and event.get(b"d") == b"I":
                    live.pop(int(event[b"i"]), None)
            frames[phase] = (data[start + len(marker):stop], live.copy())
            previous = stop

        for phase in (1, 3, 5):
            with self.subTest(phase=phase):
                screen, live = frames[phase]
                rows = list(screen_rows(screen))
                self.assertNotIn(b"begin{pmatrix}", screen)
                matrix_ids = set()
                for before, after in MATRIX_LABELS:
                    matches = [cells for line, cells in rows if before.encode() in line and after.encode() in line]
                    self.assertEqual(len(matches), 1, (before, after))
                    self.assertEqual(len(matches[0]), 1)
                    image_id = next(iter(matches[0]))
                    matrix_ids.add(image_id)
                    observed = set().union(*(cells.get(image_id, set()) for _, cells in rows))
                    self.assertGreater(live[image_id], 1)
                    self.assertEqual(len(observed), live[image_id])
                self.assertEqual(len(matrix_ids), 3)
                self.assertEqual(matrix_ids, set(live))

        narrow, live = frames[2]
        self.assertNotIn(b"begin{pmatrix}", narrow)
        self.assertEqual(len(live), 3)
        self.assertIn(PLACEHOLDER.encode(), narrow)
        editing, live = frames[4]
        self.assertEqual(editing.count(b"begin{pmatrix}"), 1)
        self.assertEqual(len(live), 2)
        switched, live = frames[6]
        self.assertNotIn(PLACEHOLDER.encode(), switched)
        self.assertFalse(live)

        summed, live = frames[7]
        self.assertEqual(len(live), 3)
        tall = [image_id for image_id, height in live.items() if height > 1]
        self.assertEqual(len(tall), 1)
        rows = list(screen_rows(summed))
        baseline = [cells for line, cells in rows if '项就是'.encode() in line and '。若'.encode() in line]
        self.assertEqual(len(baseline), 1)
        self.assertIn(tall[0], baseline[0])
        observed = set().union(*(cells.get(tall[0], set()) for _, cells in rows))
        self.assertEqual(len(observed), live[tall[0]])
        self.assertNotIn(b"\\sum_k", summed)


if __name__ == "__main__":
    unittest.main()
