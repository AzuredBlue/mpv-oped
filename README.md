# mpv-oped

An mpv script that finds the opening and ending of anime episodes by itself,
marks them as chapters and shows a skip button, like a streaming service.

It listens for the music that neighbouring episodes share. There is nothing to
mark, no online database and no key to press: open an episode and the chapters
`OP`, `Episode` and `ED` appear a moment later.

## Install

Put this folder into mpv's `scripts` folder. mpv loads it on every start.

    cp -r mpv-oped ~/.config/mpv/scripts/

On Windows it goes into `%APPDATA%\mpv\scripts\`.

It is plain Lua and needs nothing but mpv itself, tested with version 0.42. A
player that only embeds mpv also needs an mpv in `PATH` or in `mpv_path`. It works
best with an mpv that has LuaJIT, like most builds (`mpv --version -v` lists
`luajit` then). With plain Lua 5.2 the fingerprints take about 15 times as long,
some seconds per episode, still in the background.

## Use

While an opening or ending plays, there is a button at the bottom right. Click it
or press Enter to jump to the end of the section. The button only shows for the first
seconds, and again when you pause; Enter works until the section ends.

An ending that runs to the end of the file skips to the next playlist item.

The button also shows on chapters that the file itself names as an opening, ending,
credits, preview or ad, such as `OP`, `Ending`, `Credits` or `Next Episode Preview`.

Options go into `script-opts/mpv-oped.conf`:

| Option | Default | |
|---|---|---|
| `skip_key` | `ENTER` | Key that skips, only taken during a section. Empty for none |
| `auto_skip_op` | `no` | Skip openings without asking |
| `auto_skip_ed` | `no` | Skip endings and credits without asking |
| `button` | `yes` | Show the button |
| `button_time` | `3` | Seconds until the button hides |
| `button_bottom` | `5` | Least height of the button above the bottom edge, in percent of the window. Raise it if your controls cover the button |
| `mpv_path` | | mpv to listen with, if the running one cannot be found |
| `debug` | `no` | Say on the console what the script is doing |

A key set in `input.conf` wins over `skip_key`. To bind the skip there instead:

    s script-binding mpv_oped/skip

The button sits right above the controls and uses the font of the player (`osd-font`).
It works out the height of the built-in controls and of uosc from their options, and
takes what others report, such as ModernZ. Without controls, it is near the bottom edge.

### Together with other scripts

Scripts that skip chapters by name also see the chapters made here.
`chapterskip.lua`, for example, skips everything that starts with "OP" by
default, so the opening is gone before the button shows. This script knows the same
chapter names, except for prologues and intros, which are often part of the story,
so `chapterskip.lua` can be removed. Use `auto_skip_op` to go on skipping openings
without a click.

## What it does with a file

- **Named chapters**: the button uses them. If the OP or ED is among them, nothing
  is analysed.
- **Numbered chapters** (`Chapter 01`, `Chapter 02`): one that is 90 seconds long is the
  opening or ending, and needs no listening. If it starts with the file or there are two in
  the same half, the script listens as usual.
- **Netflix chapters** (`Scene 1`, `Intro`, `Scene 3`, `Credits`): `Intro` is the
  opening there if it is as long as one. The ending is still looked for, because
  `Credits` is not always in the right place.
- **Silent credits for the dubs** after the ending belong to the ending, so skipping
  it goes to the next episode. If there is a scene in between, it goes to the scene.
- **Other chapters** are kept. The new ones are added between them, or put on
  them if they mark the same cut. Only a `Credits` inside the ending is removed.
- **A single episode**, with no other one of the same show in the folder or watched before:
  only sound of 90 seconds between two silences is marked, and only if the subtitles in the
  file show that nobody talks there.
- **Films and network streams** are left alone.
- **Not certain**: nothing is marked. A wrong skip is worse than a missing one.

Known limits:

- An ending with people talking over it is not marked, because skipping it would skip
  the scene. If only its first part has that, the section starts where the talking
  ends.
- A song that only one episode has is only marked if the picture is the same as in another
  one, or like in a single episode. A scene without words right after such a song can be
  taken for a part of it if there is no silence between them.
- An opening that starts later than about 10 minutes in is not looked for.
- If the usual ending song plays in full while the picture goes back to the
  story, that part is only left out if someone talks or the song is turned down for it.

## How it works

`main.lua` runs inside mpv. If there is a stored result for the file, it shows that
at once. Otherwise it starts a second mpv, without a window, after the first frame
is on screen, and never waits for it. It watches properties instead of polling, and
between jobs nothing else runs.

The second mpv runs `worker.lua`, which

1. looks for the same scene in this and in the nearest episodes without decoding
   anything (`index.lua`). Matroska files list their keyframes, and that shows how much
   data every second takes. It is nearly the same for the same scene;
2. decodes the audio there (`decode.lua`): of an opening only its beginning and its end,
   of an ending all of it. If there is no such scene, or the audio does not agree, or it
   is another kind of file, it reads the first or last few minutes instead, and widens
   that in two steps up to the first twelve or the last eight minutes;
3. turns it into a Chromaprint fingerprint, 32 bits for every 0.12 seconds
   (`fingerprint.lua`);
4. compares it with the openings and endings already known for this show, while
   still decoding, and stops at the first hit (`detect.lua`, `match.lua`);
5. otherwise compares it with the nearest episodes. A match of a standard length
   (90 or 60 seconds) between two cuts is accepted at once. Anything else needs a
   second episode that agrees, and up to ten are asked if the first ones only have
   part of the song or talk over it, unless the usual song of the show is known;
6. places both ends on the silence around the cuts, or where the two episodes start
   and stop sounding the same, and then on the exact cut. Most files have it in their
   index. For the others, such as those of streaming services, it looks at the two
   seconds of video around each end (`frames.lua`). If the section has a standard
   length, a cut at one end places both;
7. compares how loud the song is in both. A voice on top of it shows as a difference,
   and an ending is only marked where there is none;
8. if that does not settle it, looks for two silences 90 seconds apart. They count if the
   music of one other episode or the same picture agrees with them, or if the subtitles
   show that nobody talks there (`subtitles.lua`). The index of a Matroska file lists the
   subtitles too (`matroska.lua`), so only a few lines are read.

When the current episode is done, it prepares the next one in the same way.

Decoding runs with the lowest CPU and disk priority and reads one file at a time.
Results live in `mpv-oped` in mpv's cache folder, never next to the videos. Each
file is fingerprinted once; a changed file is noticed by its size and date. The
known songs of a show stay, so new episodes work after the old ones are deleted.
Deleting the folder resets everything.

If something does not work, set `debug=yes`, or run `mpv --msg-level=mpv_oped=v FILE`.

## Tests

    mpv --no-config --idle --script=tests/test_units.lua
    python3 tests/test_player.py     # drives a real mpv with generated episodes
    python3 tests/evaluate.py -h     # compares results with named chapters
