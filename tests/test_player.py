#!/usr/bin/env python3
"""End-to-end tests: the installed folder in a real mpv, with generated episodes.

    python3 tests/test_player.py [-k part-of-a-test-name]

Needs ffmpeg and a display. With KWin, the mpv windows are on a screen that nobody sees.
Otherwise they open and close while it runs, and the mouse has to stay away from them.
Nothing outside a temporary folder is read or written.
"""
import glob, json, math, os, random, shutil, signal, socket, struct, subprocess, sys, tempfile, time, unittest
from worker import ROOT, work

RATE = 16000
DURATION = 420
# name: codec, start of the opening, start of the ending (None: not there)
EPISODES = {
    1: ("aac", None, 326.0),        # no opening
    2: ("libopus", 0.0, 300.0),
    3: ("flac", 41.3, 330.0),       # the ending runs to the end of the file
    4: ("ac3", 95.7, 290.5),
    5: ("eac3", 12.0, 310.0),
}
NOTES = [
    struct.pack("<4000h", *(int(6000 * math.sin(2 * math.pi * f * i / RATE) * min(1, i / 200, (4000 - i) / 200)
                                + 3000 * math.sin(3 * math.pi * f * i / RATE)) for i in range(4000)))
    for f in (110 * 2 ** (k / 12) for k in range(40))
]


def music(seed, seconds):
    """A tune of quarter-second notes that is the same for the same seed."""
    notes = random.Random(seed)
    return b"".join(notes.choice(NOTES) for _ in range(math.ceil(seconds * 4)))[: int(seconds * RATE) * 2]


def episode_audio(number, opening, ending):
    audio = bytearray(music(f"story {number}", DURATION))
    for name, start in (("opening", opening), ("ending", ending)):
        if start is not None:
            a = int(start * RATE) * 2
            section = bytes(8000) + music(name, 89.5) + bytes(8000)
            audio[a : a + int(90 * RATE) * 2] = section[: int(90 * RATE) * 2]
    return bytes(audio[: DURATION * RATE * 2])


def make_episode(folder, number, chapters=None, tracks=("jpn",), cards=None):
    """With `cards`, there is only a jingle and silence from that time on."""
    codec, opening, ending = EPISODES[number]
    audio = episode_audio(number, opening, ending)
    if cards:
        audio = (audio[: int(cards * RATE) * 2] + bytes(RATE * 2) + music("jingle", 3)).ljust(len(audio), b"\0")
    path = os.path.join(folder, f"[Group] Test Show - {number:02} (1080p) [ABCD{number:04}].mkv")
    command = ["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", f"color=0x203040:s=320x180:r=5:d={DURATION}",
               "-f", "s16le", "-ar", str(RATE), "-ac", "1", "-i", "-"]
    maps = ["-map", "0:v"] + ["-map", "1:a"] * len(tracks)
    if chapters:
        meta = path + ".txt"
        with open(meta, "w") as f:
            f.write(";FFMETADATA1\n")
            for (start, title), (end, _) in zip(chapters, chapters[1:] + [(DURATION, "")]):
                f.write(f"[CHAPTER]\nTIMEBASE=1/1000\nSTART={int(start*1000)}\nEND={int(end*1000)}\ntitle={title}\n")
        command += ["-i", meta, "-map_chapters", "2"]
    for i, lang in enumerate(tracks):
        maps += [f"-metadata:s:a:{i}", f"language={lang}"]
    rate = ["-ar", "48000"] if codec != "flac" else []
    subprocess.run([*command, *maps, "-c:v", "libx264", "-preset", "ultrafast", "-c:a", codec, *rate, path],
                   input=audio, check=True)
    return path


class Mpv:
    def __init__(self, config, *args):
        self.folder = tempfile.mkdtemp(prefix="oped-ipc-")
        address = os.path.join(self.folder, "socket")
        self.log = os.path.join(self.folder, "log")
        self.process = subprocess.Popen(
            ["mpv", "--config-dir=" + config, "--input-ipc-server=" + address, "--log-file=" + self.log,
             "--msg-level=all=no", *args],
            env=dict(os.environ, XDG_CACHE_HOME=os.path.join(config, "cache")))
        self.socket = socket.socket(socket.AF_UNIX)
        while True:
            try:
                self.socket.connect(address)
                break
            except OSError:
                time.sleep(0.005)
        self.lines = self.socket.makefile("r")
        self.count = 0

    def command(self, *args):
        self.count += 1
        self.socket.sendall((json.dumps({"command": args, "request_id": self.count}) + "\n").encode())
        for line in self.lines:
            reply = json.loads(line)
            if reply.get("request_id") == self.count and "error" in reply:
                return reply.get("data")

    def get(self, name):
        return self.command("get_property", name)

    def wait(self, what, condition, timeout=20):
        end = time.time() + timeout
        while time.time() < end:
            value = condition()
            if value:
                return value
            time.sleep(0.02)
        raise AssertionError("timed out waiting for " + what)

    def wait_time(self, low, high):
        return self.wait(f"a position in {low}-{high}", lambda: low <= (self.get("time-pos") or -1) <= high)

    def chapters(self):
        return [(c["title"], c["time"]) for c in self.get("chapter-list") or []]

    def wait_chapters(self, *titles):
        self.wait(f"chapters {titles}, got {self.chapters()}", lambda: [t for t, _ in self.chapters()] == list(titles))
        return dict((f"{t}{i}", s) for i, (t, s) in enumerate(self.chapters()))

    def seek(self, to):
        self.command("seek", to, "absolute+exact")
        self.wait_time(to - 0.2, to + 1)

    def close(self):
        if self.process.poll() is None:
            self.command("quit")
            self.process.wait(10)
        self.socket.close()
        shutil.rmtree(self.folder)


class PlayerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.base = tempfile.mkdtemp(prefix="oped-test-")
        cls.show = os.path.join(cls.base, "Test Show")
        os.mkdir(cls.show)
        cls.files = {n: make_episode(cls.show, n) for n in EPISODES}

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.base)

    def setUp(self):
        self.players = []
        self.config = tempfile.mkdtemp(prefix="config-", dir=self.base)
        script = os.path.join(self.config, "scripts", "mpv-oped")
        os.makedirs(script)
        for path in glob.glob(os.path.join(ROOT, "*.lua")):
            shutil.copy(path, script)
        with open(os.path.join(self.config, "mpv.conf"), "w") as f:
            f.write("ao=null\nosc=no\nkeep-open=yes\ngeometry=1280x720\n")
            if os.environ.get("OPED_TEST_XVFB"):
                # Xvfb reports no refresh rate. Use Mesa for window screenshots and mouse tests.
                f.write("display-fps-override=60\nvo=gpu\ngpu-sw=yes\ngpu-context=x11egl\n")
        # Stands in for any other script that uses the left button.
        with open(os.path.join(self.config, "scripts", "clicks.lua"), "w") as f:
            f.write('local n = 0\nmp.add_key_binding("MOUSE_BTN0", "click", function(e)\n'
                    'if e.event == "down" then n = n + 1; mp.set_property_native("user-data/clicks", n) end\n'
                    'end, {complex = true})\n')

    def tearDown(self):
        for player in self.players:
            player.close()

    def play(self, *args):
        self.players.append(Mpv(self.config, *args))
        return self.players[-1]

    def work(self, kind, path, lang="jpn", aid=None):
        return work(kind, os.path.join(self.config, "cache", "mpv", "mpv-oped"), path, lang, aid)

    def click(self, player, x, y):
        player.command("mouse", x, y)
        time.sleep(0.1)
        player.command("keydown", "MBTN_LEFT")
        player.command("keyup", "MBTN_LEFT")

    def test_every_codec_and_position(self):
        for number, (codec, opening, ending) in EPISODES.items():
            for kind, truth in (("op", opening), ("ed", ending)):
                with self.subTest(codec=codec, kind=kind):
                    found = self.work(kind, self.files[number])[kind]
                    if truth is None:
                        self.assertFalse(found)
                    else:
                        self.assertAlmostEqual(found["start"], truth, delta=0.5)
                        self.assertAlmostEqual(found["stop"], truth + 90, delta=0.5)

    def test_mp4_and_matroska_siblings(self):
        folder = tempfile.mkdtemp(dir=self.base)
        shutil.copy(self.files[3], folder)
        path = os.path.join(folder, "Test Show - 04.mp4")
        subprocess.run(["ffmpeg", "-v", "error", "-i", self.files[4], "-c:v", "copy", "-c:a", "aac", path],
                       check=True)
        for kind, start in (("op", 95.7), ("ed", 290.5)):
            section = self.work(kind, path)[kind]
            self.assertAlmostEqual(section["start"], start, delta=0.5)
            self.assertAlmostEqual(section["stop"], start + 90, delta=0.5)

    def test_corrupt_file_replaced_after_failure(self):
        folder = tempfile.mkdtemp(dir=self.base)
        shutil.copy(self.files[3], folder)
        path = os.path.join(folder, "Test Show - 04.mkv")
        with open(path, "wb") as file:
            file.write(b"\x1aE\xdf\xa3\xff")
        self.assertIn("error", self.work("op", path))
        shutil.copy(self.files[4], path)
        self.assertAlmostEqual(self.work("op", path)["op"]["start"], 95.7, delta=0.5)

    def test_audio_that_starts_late(self):
        folder = os.path.join(self.config, "Test Show")
        os.mkdir(folder)
        shutil.copy(self.files[3], folder)
        late = os.path.join(folder, os.path.basename(self.files[4]))
        subprocess.run(["ffmpeg", "-v", "error", "-i", self.files[4], "-map", "0", "-c:v", "copy",
                        "-af", "atrim=start=1.5", "-c:a", "flac", late], check=True)
        for kind in ("op", "ed"):
            truth = EPISODES[4][1 if kind == "op" else 2]
            self.assertAlmostEqual(self.work(kind, late)[kind]["start"], truth, delta=0.5)

    def test_chapters_then_cached(self):
        player = self.play(self.files[4])
        chapters = player.wait_chapters("OP", "Episode", "ED", "Episode")
        self.assertAlmostEqual(chapters["OP0"], 95.7, delta=0.5)
        self.assertAlmostEqual(chapters["Episode1"], 185.7, delta=0.5)
        self.assertAlmostEqual(chapters["ED2"], 290.5, delta=0.5)
        self.assertAlmostEqual(chapters["Episode3"], 380.5, delta=0.5)
        player.close()
        self.players.clear()
        player = self.play("--pause", self.files[4])
        player.wait_chapters("OP", "Episode", "ED", "Episode")
        with open(player.log) as log:
            text = log.read()
        self.assertIn("mpv_oped] cached:", text)
        self.assertNotIn("mpv_oped] op:", text)
        self.assertNotIn("mpv_oped] ed:", text)

    def test_button_click_and_other_clicks(self):
        player = self.play(self.files[4])
        player.wait_chapters("OP", "Episode", "ED", "Episode")
        self.click(player, 1190, 666)  # not in a section: no button there
        player.wait("the other script to get the click", lambda: player.get("user-data/clicks") == 1)
        player.seek(100)
        time.sleep(0.4)
        self.click(player, 400, 300)  # in the section, beside the button
        player.wait("the other script to get the click", lambda: player.get("user-data/clicks") == 2)
        player.command("mouse", 1190, 666)
        time.sleep(0.1)
        player.command("keydown", "MBTN_LEFT")  # dragged off the button
        player.command("mouse", 400, 300)
        player.command("keyup", "MBTN_LEFT")
        time.sleep(0.2)
        self.assertLess(player.get("time-pos"), 110)
        self.click(player, 1190, 666)
        player.wait_time(185, 188)
        self.assertEqual(player.get("user-data/clicks"), 2)
        self.click(player, 1190, 666)  # the button is gone
        player.wait("the other script to get the click", lambda: player.get("user-data/clicks") == 3)

    def test_moving_the_mouse_keeps_and_shows_the_button(self):
        player = self.play("--script-opts=mpv-oped-button_time=1", self.files[4])
        player.wait_chapters("OP", "Episode", "ED", "Episode")
        player.command("mouse", 300, 300)
        player.seek(100)
        time.sleep(0.6)
        self.assertTrue(self.button_drawn(player))
        player.command("mouse", 1190, 666)  # onto the button: the full time starts again
        time.sleep(0.7)
        self.assertTrue(self.button_drawn(player))
        player.command("mouse", 1180, 662)  # and with every move on it
        time.sleep(0.7)
        self.assertTrue(self.button_drawn(player))
        time.sleep(0.9)  # but the cursor stays there
        self.assertFalse(self.button_drawn(player))
        # Hidden: a click without a move is not for the button.
        player.command("keydown", "MBTN_LEFT")
        player.command("keyup", "MBTN_LEFT")
        player.wait("the other script to get the click", lambda: player.get("user-data/clicks") == 1)
        self.assertFalse(self.button_drawn(player))
        player.command("mouse", 400, 300)  # moving anywhere brings it back
        time.sleep(0.4)
        self.assertTrue(self.button_drawn(player))
        time.sleep(1.2)
        self.assertFalse(self.button_drawn(player))
        player.command("mouse", 1190, 666)  # straight onto its place too
        time.sleep(0.4)
        self.assertTrue(self.button_drawn(player))
        player.command("keydown", "MBTN_LEFT")
        player.command("keyup", "MBTN_LEFT")
        player.wait_time(185, 188)
        player.command("mouse", 400, 300)  # outside the section it stays away
        time.sleep(0.4)
        self.assertFalse(self.button_drawn(player))

    def test_moving_the_mouse_shows_the_button_for_a_shorter_time(self):
        player = self.play("--script-opts=mpv-oped-button_time=2.5,mpv-oped-button_move_time=0.6", self.files[4])
        player.wait_chapters("OP", "Episode", "ED", "Episode")
        player.command("mouse", 300, 300)
        player.seek(100)
        time.sleep(0.4)
        player.command("mouse", 400, 300)  # does not cut the first time short
        time.sleep(1.3)
        self.assertTrue(self.button_drawn(player))
        time.sleep(1.6)
        self.assertFalse(self.button_drawn(player))
        player.command("mouse", 300, 300)
        time.sleep(0.4)
        self.assertTrue(self.button_drawn(player))
        time.sleep(0.8)
        self.assertFalse(self.button_drawn(player))

    def test_expressive_osc_draws_the_button(self):
        player = self.play(self.files[4])
        player.command("set_property", "user-data/expressive-osc/skip", True)
        player.wait_chapters("OP", "Episode", "ED", "Episode")
        section = "user-data/mpv-oped/section"
        self.assertFalse(player.get(section))
        player.seek(100)
        info = player.wait("the section", lambda: player.get(section))
        self.assertEqual((info["label"], info["kind"]), ("Skip Opening", "op"))
        time.sleep(0.4)
        self.assertFalse(self.button_drawn(player))
        player.command("script-binding", "mpv_oped/skip")
        player.wait_time(info["stop"] - 0.2, info["stop"] + 1)
        player.wait("the section to end", lambda: not player.get(section))

    def test_skip_key_works_while_the_button_is_hidden(self):
        player = self.play("--script-opts=mpv-oped-button_time=1", self.files[4])
        player.wait_chapters("OP", "Episode", "ED", "Episode")
        player.command("mouse", 300, 300)
        player.seek(100)
        time.sleep(1.8)
        self.assertFalse(self.button_drawn(player))
        player.command("keypress", "ENTER")
        player.wait_time(185, 188)

    def test_pausing_shows_the_button_again(self):
        player = self.play("--script-opts=mpv-oped-button_time=1", self.files[3])
        player.wait_chapters("OP", "Episode", "ED")
        player.command("mouse", 300, 300)
        player.seek(50)
        time.sleep(1.8)
        self.assertFalse(self.button_drawn(player))
        player.command("set_property", "pause", True)
        time.sleep(0.4)
        self.assertTrue(self.button_drawn(player))
        time.sleep(1.4)  # it hides while paused too
        self.assertFalse(self.button_drawn(player))
        player.command("set_property", "pause", False)
        time.sleep(0.4)  # playing on does not show it
        self.assertFalse(self.button_drawn(player))
        player.command("set_property", "pause", True)
        time.sleep(0.4)
        self.assertTrue(self.button_drawn(player))
        self.click(player, 1190, 666)
        player.wait_time(131, 132)
        time.sleep(0.4)
        self.assertFalse(self.button_drawn(player))
        player.command("set_property", "pause", False)
        player.seek(417)
        player.wait("the end", lambda: player.get("eof-reached"))
        time.sleep(0.4)  # paused by keep-open: nothing left to skip
        self.assertFalse(self.button_drawn(player))

    def test_button_keeps_clear_of_the_controls(self):
        with open(os.path.join(self.config, "scripts", "uosc.lua"), "w") as f:
            f.write('mp.set_key_bindings({{"MBTN_RIGHT", function() end}}, "mbtn_right")\n')
        os.mkdir(os.path.join(self.config, "script-opts"))
        with open(os.path.join(self.config, "script-opts", "uosc.conf"), "w") as f:
            f.write("# comment\ntimeline_size=150\ncontrols_size=32\ncolor=\nunknown=1\n")
        player = self.play(self.files[4])
        player.wait_chapters("OP", "Episode", "ED", "Episode")
        player.command("mouse", 300, 300)
        player.seek(100)
        time.sleep(0.4)
        self.assertFalse(self.button_drawn(player))
        self.assertTrue(self.button_drawn(player, 720 - 191 - 9 - 36))  # above 150 + 1 + 8 + 32
        # What the controls report wins if it is more.
        player.command("set_property", "user-data/osc/margins", {"l": 0, "r": 0, "t": 0, "b": 0.5})
        time.sleep(0.2)
        self.assertTrue(self.button_drawn(player, 360 - 9 - 36))

    def test_debug_lines(self):
        for debug, expected in (("yes", True), ("no", False)):
            output = subprocess.run(
                ["mpv", "--config-dir=" + self.config, "--script-opts=mpv-oped-debug=" + debug, "--ao=null", "--vo=null",
                 "--msg-level=all=status", "--keep-open=no", "--end=4", self.files[4]], capture_output=True, text=True,
                env=dict(os.environ, XDG_CACHE_HOME=os.path.join(self.config, "cache " + debug))).stdout
            for line in ("compared with episode", "chapter OP set"):
                self.assertEqual(line in output, expected, output)

    def button_drawn(self, player, y=648):
        shot = os.path.join(self.base, "shot.png")
        player.command("screenshot-to-file", shot, "window")
        raw = subprocess.run(["ffmpeg", "-v", "error", "-i", shot, "-vf", f"crop=110:30:1135:{y + 3}", "-f", "rawvideo",
                              "-pix_fmt", "gray", "-"], capture_output=True).stdout
        return max(raw) - min(raw) > 100

    def test_skip_key_only_in_sections(self):
        player = self.play(self.files[4], self.files[5])
        player.wait_chapters("OP", "Episode", "ED", "Episode")
        def bound():
            return any("oped-skip-key" in b["cmd"] and b["key"] == "ENTER"
                       for b in player.get("input-bindings"))

        player.seek(100)
        player.wait("the skip binding", bound, 2)
        player.command("keypress", "ENTER")
        player.wait_time(185, 188)
        # Seeking publishes time-pos before the chapter observer has
        # necessarily returned Enter to mpv.
        player.wait("Enter to be released", lambda: not bound(), 2)
        self.assertEqual(player.get("playlist-pos"), 0)
        player.command("keypress", "ENTER")  # mpv's own binding: next file
        player.wait("the next file", lambda: player.get("playlist-pos") == 1)

    def test_automatic_skipping_once_and_separately(self):
        player = self.play("--script-opts=mpv-oped-auto_skip_op=yes", self.files[4])
        player.wait_chapters("OP", "Episode", "ED", "Episode")
        player.seek(94)
        player.wait_time(185, 190)
        player.command("seek", 100, "absolute+exact")
        time.sleep(1)
        self.assertLess(player.get("time-pos"), 105)
        player.command("seek", 289, "absolute+exact")
        time.sleep(2.5)
        self.assertLess(player.get("time-pos"), 300)

    def test_ending_at_the_end_of_the_file(self):
        player = self.play(self.files[3], self.files[4])
        player.wait_chapters("OP", "Episode", "ED")
        player.seek(340)
        time.sleep(0.2)
        player.command("keypress", "ENTER")
        player.wait("the next file", lambda: player.get("playlist-pos") == 1)
        player.command("loadfile", self.files[3])
        player.wait_chapters("OP", "Episode", "ED")
        player.seek(340)
        time.sleep(0.2)
        player.command("keypress", "ENTER")
        player.wait("the end", lambda: player.get("eof-reached"))

    def test_named_chapters_are_left_alone(self):
        folder = os.path.join(self.base, "named")
        os.makedirs(folder, exist_ok=True)
        chapters = [(0, "Intro"), (95, "Opening"), (185, "Part A"), (240, "Operation"), (300, "ED 1"), (390, "Preview")]
        player = self.play(make_episode(folder, 4, chapters))
        time.sleep(1.5)
        self.assertEqual(player.chapters(), [(t, s) for s, t in chapters])
        player.seek(100)
        time.sleep(0.3)
        player.command("keypress", "ENTER")
        player.wait_time(184.9, 188)
        player.seek(305)
        time.sleep(0.3)
        player.command("keypress", "ENTER")
        player.wait_time(389.9, 392)
        player.command("keypress", "ENTER")
        player.wait("the end", lambda: player.get("eof-reached"))

    def test_named_credits_and_preview(self):
        folder = os.path.join(self.base, "credits", "Test Show")
        os.makedirs(folder, exist_ok=True)
        make_episode(folder, 5)
        player = self.play(make_episode(folder, 4, [(0, "Intro"), (20, "Episode Preview"), (50, "Credits End"),
                                                    (290.3, "Credits"), (400, "Next Episode Preview")]))
        player.wait_chapters("Intro", "Episode Preview", "Credits End", "OP", "Episode", "ED (Credits)", "Episode",
                             "Next Episode Preview")
        for start, stop in ((25, 50), (300, 380), (385, 400)):
            player.seek(start)
            time.sleep(0.3)
            player.command("keypress", "ENTER")
            player.wait_time(stop - 0.1, stop + 2)
        player.seek(60)  # "Credits End" is not a section
        time.sleep(0.4)
        self.assertFalse(self.button_drawn(player))

    def test_netflix_chapters_and_silent_credits(self):
        folder = os.path.join(self.base, "netflix", "Test Show")
        os.makedirs(folder, exist_ok=True)
        make_episode(folder, 2, cards=390)
        path = make_episode(folder, 4, [(0, "Scene 1"), (95.7, "Intro"), (182.7, "Scene 3"), (290.5, "Credits")], cards=380.5)
        found = self.work("ed", path)
        self.assertEqual(found["how"], "episodes")
        self.assertAlmostEqual(found["ed"]["start"], 290.5, delta=0.5)
        self.assertAlmostEqual(found["ed"]["stop"], DURATION, delta=0.1)
        player = self.play(path, self.files[5])
        chapters = player.wait_chapters("Scene 1", "OP (Intro)", "Scene 3", "ED (Credits)")
        self.assertAlmostEqual(chapters["Scene 32"], 185.7, delta=0.01)
        player.seek(100)
        time.sleep(0.2)
        player.command("keypress", "ENTER")
        player.wait_time(185, 188)
        player.seek(295)
        time.sleep(0.2)
        with open(player.log) as log:
            self.assertNotIn("mpv_oped] op:", log.read())
        player.command("keypress", "ENTER")
        player.wait("the next file", lambda: player.get("playlist-pos") == 1)

    def test_credits_inside_the_ending(self):
        # The ending is from 330 to the end of the file.
        for credits in (336.5, DURATION - 0.7):
            with self.subTest(credits=credits):
                folder = os.path.join(self.base, f"credits at {credits}", "Test Show")
                os.makedirs(folder)
                make_episode(folder, 5)
                path = make_episode(folder, 3, [(0, "Scene 1"), (credits, "Credits")])
                player = self.play(path, self.files[4])
                chapters = player.wait_chapters("Scene 1", "OP", "Episode", "ED")
                self.assertAlmostEqual(chapters["ED3"], 330, delta=0.5)
                player.seek(340)
                time.sleep(0.2)
                player.command("keypress", "ENTER")
                player.wait("the next file", lambda: player.get("playlist-pos") == 1)

    def test_other_chapters_are_kept(self):
        folder = os.path.join(self.base, "merged", "Test Show")
        os.makedirs(folder, exist_ok=True)
        make_episode(folder, 5)
        player = self.play(make_episode(folder, 4, [(0, "Chapter 1"), (95.5, "Chapter 2"), (240, "Chapter 3")]))
        chapters = player.wait_chapters("Chapter 1", "OP (Chapter 2)", "Episode", "Chapter 3", "ED", "Episode")
        self.assertAlmostEqual(chapters["OP (Chapter 2)1"], 95.5, delta=0.01)

    def test_a_numbered_chapter_as_long_as_a_song_is_one(self):
        # Alone in its folder, so that listening cannot find anything.
        folder = os.path.join(self.base, "numbered", "Test Show")
        os.makedirs(folder)
        player = self.play(make_episode(folder, 4, [(0, "Chapter 1"), (95.7, "Chapter 2"), (185.7, "Chapter 3"),
                                                    (290.5, "Chapter 4"), (380.5, "Chapter 5")]))
        player.wait_chapters("Chapter 1", "OP (Chapter 2)", "Chapter 3", "ED (Chapter 4)", "Chapter 5")
        for start, stop in ((100, 185.7), (300, 380.5)):
            player.seek(start)
            time.sleep(0.3)
            player.command("keypress", "ENTER")
            player.wait_time(stop - 0.1, stop + 2)
        with open(player.log) as log:
            self.assertNotIn("started a background mpv", log.read())

    def test_named_story_chapters_are_not_songs_by_duration(self):
        folder = tempfile.mkdtemp(dir=self.base)
        chapters = [(0, "Start"), (4, "Recap"), (94, "Part A"), (215, "Part B"), (305, "Finale")]
        path = make_episode(folder, 4, chapters)
        player = self.play("--script-opts=mpv-oped-auto_skip_op=yes,mpv-oped-auto_skip_ed=yes", path)
        player.wait_time(0.1, 3)
        for start in (10, 220):
            player.command("seek", start, "absolute+exact")
            player.wait("seek into the story", lambda: (player.get("time-pos") or 0) >= start)
            time.sleep(0.4)
            self.assertLess(player.get("time-pos"), start + 3)
        self.assertEqual(player.chapters(), [(title, start) for start, title in chapters])

    def test_the_other_section_is_still_listened_for(self):
        folder = os.path.join(self.base, "half numbered", "Test Show")
        os.makedirs(folder)
        make_episode(folder, 5)
        player = self.play(make_episode(folder, 4, [(0, "Chapter 1"), (290.5, "Chapter 2"), (380.5, "Chapter 3")]))
        player.wait_chapters("Chapter 1", "OP", "Episode", "ED (Chapter 2)", "Chapter 3")

    def test_numbered_chapters_that_could_be_something_else(self):
        for name, seconds, times in (("prologue", DURATION, (0, 90, 200)), ("two", DURATION, (0, 215, 305, 395)),
                                     ("clip", 200, (0, 20, 110))):
            with self.subTest(name):
                folder = os.path.join(self.base, name)
                os.makedirs(folder)
                chapters = [(start, f"Chapter {i + 1}") for i, start in enumerate(times)]
                path = os.path.join(folder, "Test Show - 04.mkv")
                subprocess.run(["ffmpeg", "-v", "error", "-i", make_episode(folder, 4, chapters), "-t", str(seconds),
                                "-c", "copy", path], check=True)
                player = self.play(path)
                time.sleep(1.5)
                self.assertEqual(player.chapters(), [(title, start) for start, title in chapters])

    def test_template_after_older_episodes_are_deleted(self):
        folder = os.path.join(self.base, "weekly", "Test Show")
        os.makedirs(folder, exist_ok=True)
        old = [make_episode(folder, 2), make_episode(folder, 3)]
        for kind in ("op", "ed"):
            self.assertTrue(self.work(kind, old[0])[kind])
        for path in old:
            os.remove(path)
        new = make_episode(folder, 5)
        for kind in ("op", "ed"):
            reply = self.work(kind, new)
            self.assertEqual(reply["how"], "template")
            # Includes starting mpv. Shared runners can be slower than a local player.
            self.assertLess(reply["ms"], int(os.environ.get("OPED_TEMPLATE_BUDGET_MS", "1000")))

    def test_same_language_is_compared(self):
        folder = os.path.join(self.base, "dual", "Test Show")
        os.makedirs(folder, exist_ok=True)
        make_episode(folder, 2, tracks=("eng", "jpn"))
        make_episode(folder, 3, tracks=("eng",))
        both = make_episode(folder, 4, tracks=("jpn", "eng"))
        self.assertTrue(self.work("op", both, aid=1)["op"])
        os.remove(os.path.join(folder, os.path.basename(self.files[2])))
        self.assertFalse(self.work("ed", both, aid=1)["ed"])

    def test_without_a_config_nothing_lands_in_the_current_folder(self):
        here, temporary = os.path.join(self.config, "here"), os.path.join(self.config, "temporary")
        os.mkdir(here)
        os.mkdir(temporary)
        subprocess.run(["mpv", "--no-config", "--script=" + ROOT, "--ao=null", "--vo=null", "--really-quiet",
                        "--end=4", self.files[4]], cwd=here, env=dict(os.environ, TMPDIR=temporary), check=True)
        self.assertEqual(os.listdir(here), [])
        self.assertEqual(os.listdir(temporary), ["mpv-oped"])

    def test_lone_files_streams_and_a_missing_mpv(self):
        folder = os.path.join(self.base, "lone")
        os.makedirs(folder, exist_ok=True)
        lone = shutil.copy(self.files[4], os.path.join(folder, "Some Film.mkv"))
        player = self.play(lone)
        player.wait_time(1, 9)
        self.assertEqual(player.chapters(), [])
        stream = self.play("edl://" + self.files[4])
        stream.wait_time(1, 9)
        with open(stream.log) as log:
            self.assertNotIn("mpv_oped] cached:", log.read())
        broken = self.play("--script-opts=mpv-oped-mpv_path=/nowhere/mpv", self.files[4])
        broken.wait_time(1, 9)
        self.assertEqual(broken.chapters(), [])

    def test_one_episode_whose_subtitles_show_that_nobody_talks(self):
        folder = os.path.join(self.base, "single")
        os.makedirs(folder, exist_ok=True)
        lines = os.path.join(folder, "lines.srt")
        with open(lines, "w") as f:
            for i, second in enumerate(range(0, DURATION - 4, 4)):
                if not (92 < second < 186 or 287 < second < 381):
                    at = f"00:{second // 60:02}:{second % 60:02}"
                    f.write(f"{i + 1}\n{at},000 --> {at},900\nHello\n\n")
        single = os.path.join(folder, "Other Show - 04.mkv")
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", self.files[4], "-i", lines, "-map", "0", "-map", "1",
                        "-c", "copy", "-c:s", "ass", single], check=True)
        got = self.play(single).wait_chapters("OP", "Episode", "ED", "Episode")
        self.assertAlmostEqual(got["OP0"], 95.7, delta=0.5)
        self.assertAlmostEqual(got["ED2"], 290.5, delta=0.5)

    def test_nothing_is_left_running(self):
        player = self.play(self.files[4])
        player.wait_chapters("OP", "Episode", "ED", "Episode")
        time.sleep(1)
        self.assertEqual(self.workers(), [])
        self.assertEqual(glob.glob(os.path.join(self.config, "cache", "**", "*.pcm"), recursive=True), [])
        # Quitting in the middle of the work ends the worker.
        shutil.rmtree(os.path.join(self.config, "cache"))
        second = self.play(self.files[2])
        second.wait("the worker", self.workers)
        second.process.send_signal(signal.SIGTERM)
        second.process.wait(10)
        player.wait("the worker to end", lambda: not self.workers(), 3)

    def workers(self):
        found = []
        for pid in filter(str.isdigit, os.listdir("/proc")):
            try:
                with open(f"/proc/{pid}/cmdline") as f:
                    line = f.read()
            except OSError:
                continue
            if self.config in line and "mpv-oped-job=" in line:
                found.append(line)
        return found


def hide_windows():
    """Starts a KWin without a monitor for the windows. It has a bus and settings of its own."""
    folder = tempfile.mkdtemp(prefix="oped-screen-")
    name = os.path.basename(folder)
    # It ends when the program that it starts does, and that one waits for the end of the tests.
    screen = subprocess.Popen(
        ["sh", "-c", '"$@"; rm -r "$0"', folder,
         "dbus-run-session", "--", "kwin_wayland", "--virtual", "--width", "1920", "--height", "1080",
         "--no-lockscreen", "--no-global-shortcuts", "--socket", name,
         "--exit-with-session", f"tail --pid={os.getpid()} -f /dev/null"],
        env=dict(os.environ, XDG_CONFIG_HOME=folder, XDG_CACHE_HOME=folder, XDG_DATA_HOME=folder),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    end = time.time() + 10
    while not os.path.exists(os.path.join(os.environ["XDG_RUNTIME_DIR"], name)):
        if time.time() > end or screen.poll() is not None:
            sys.exit("cannot start a hidden screen")
        time.sleep(0.05)
    os.environ["WAYLAND_DISPLAY"] = name
    os.environ.pop("DISPLAY", None)


if __name__ == "__main__":
    if not shutil.which("ffmpeg"):
        sys.exit("ffmpeg is needed to generate the episodes")
    if all(map(shutil.which, ("kwin_wayland", "dbus-run-session"))):
        hide_windows()
    unittest.main(verbosity=2)
