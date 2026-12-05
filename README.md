# Andromarchy

[Waydroid](https://waydro.id) in the Omarchy bar: start and stop Android, launch
your Android apps, see what Android costs in memory and CPU, and find out why it
misbehaves.

![Andromarchy panel](preview.png)

## What it does

- **Bar icon**: dim when Android is stopped, lit when it runs, in the urgent
  colour when a health check fails. Left click opens the panel, right click
  opens Android.
- **Open / Stop / Restart**. Closing the Waydroid window leaves Android running
  in the background; **Stop** really shuts it down and gives the memory back.
- **Container on demand**. `waydroid-container` can stay disabled at boot:
  **Open** (and a right click on the icon) starts it first, through `pkexec`,
  then Android. Once Android is stopped, **Container off** stops it again.
- **Built-in binder ready for Android**. On kernels with binder built in (Rust
  Binder, as in `linux-omarchy` 7.2.8 and later), binderfs creates Waydroid's
  nodes readable by root only, and every Android service aborts at start.
  **Open** creates `anbox-binder`, `anbox-vndbinder` and `anbox-hwbinder` itself,
  `0666` like Android's own `/dev/binder`, before starting the container.
- **Usage**: memory Android actually holds (not the image page cache), its CPU,
  and which of your apps are running.
- **Health checks**:
  - binder is available (built into the kernel, or as a DKMS module), and with a
    built-in binder, that the node `waydroid.cfg` names exists and is open to
    Android;
  - ufw, when active, allows DHCP, DNS and forwarding on `waydroid0`;
  - libhoudini is installed, so ARM-only apps and games run, with a
    **Reinstall** button;
  - Android actually has network, with a **Check** button. When Android lost
    its network, **Restart** fixes it.
- **On-screen keyboard**: Waydroid shows Android a physical keyboard, so
  Android hides its own, and text fields that wait for it (Unity games, such as
  EA's age prompt) get no keys at all. The health check reads
  `show_ime_with_hard_keyboard` and the active keyboard app, and **Show**
  brings the on-screen keyboard back. Applies at once, no restart.
- **Every Waydroid setting** documented in
  [Waydroid's property options](https://docs.waydro.id/usage/waydroid-prop-options),
  so nothing needs `waydroid prop set` by hand:
  - **Display**: resolution presets, or any width and height, width and height
    padding, multi-window mode (`multi_windows`), so Android fits a tile;
  - **Behaviour**: suspend when idle (`suspend`), hotplugged devices
    (`uevent`), reverse scrolling (`reverse_scrolling`), and touch or Wi-Fi for
    every app at once (`fake_touch` / `fake_wifi` set to `*`);
  - **Debug** (folded away): `no_presentation`, `invert_colors`,
    `cursor_on_subsurface`, `cursor_force_shm`, `no_background_subsurface`,
    `use_subsurface`.

  On/off settings have three states: **default** (unset, Waydroid decides),
  **on** and **off**; a click moves to the next one. Number fields apply on
  Enter; an empty field resets the setting.
- **Apps**: one click opens any Android app. Each app has a **Touch** toggle
  (`persist.waydroid.fake_touch`): games that ignore mouse clicks, such as
  picking an attack target, get finger taps instead. A **Wi-Fi** toggle
  (`persist.waydroid.fake_wifi`) makes apps that refuse to run without Wi-Fi
  see one. Android caps each list at 91 characters; the panel says so.
- **Macros**: **Record** what you do in Android, then replay it once, 5 or 20
  times or forever, at half, normal or double speed. Clicks and drags always;
  typing only when **Keyboard** is on. Each macro keeps its timing and is
  rescaled if Android's resolution changed. See [Macros](#macros).
- **Keys in the panel**: `o` open, `s` stop, `r` refresh, `Esc` close.

Waydroid settings can only be changed while Android runs, and apply after a
restart; the panel reminds you. The widget only writes the documented
`persist.waydroid.*` keys.

## Requirements

- Waydroid, initialised (`sudo waydroid init`), with binder available in the
  kernel.
- `jq` (Omarchy ships it).
- Optional, for macros: `python3` and `adb` (`sudo pacman -S android-tools`).
- `pkexec` (polkit) for the root actions (container, network and keyboard checks, macro input, libhoudini).
- Optional, for **Reinstall** of libhoudini:
  [casualsnek/waydroid_script](https://github.com/casualsnek/waydroid_script)
  cloned with its virtual environment, by default in
  `~/.local/share/waydroid_script`, at the reviewed commit. **Reinstall** runs it
  as root, so `andromarchy-root.sh` refuses any other commit:

  ```bash
  git clone https://github.com/casualsnek/waydroid_script ~/.local/share/waydroid_script &&
    git -C ~/.local/share/waydroid_script checkout --detach 48dbfaf34a6ddbe78688c530f9ba1c26522aafb2 &&
    cd ~/.local/share/waydroid_script &&
    python -m venv venv && venv/bin/pip install -r requirements.txt
  ```

## Tap under the pointer

Waydroid gives Android the mouse as a mouse. **Touch** (`fake_touch`) only
relabels the click's source, so web pages inside apps — EA's age prompt in
Command & Conquer Rivals, sign-in pages — still see a mouse and ignore it.
`andromarchy-tap.sh` sends a real finger tap where the pointer is, through
`adb` (no password). Bind it to a key in `~/.config/hypr/bindings.lua`:

```lua
o.bind("SUPER + ALT + T", "Android: tap under the pointer",
  "~/.config/omarchy/plugins/io.github.dedeanth.andromarchy/andromarchy-tap.sh")
```

Point at the button or field and press the key. `--dry-run` prints where it
would tap. It maps the window onto Android's whole screen, so in multi-window
mode, where a window shows only part of the screen, taps may land off target.
Needs `adb` (`sudo pacman -S android-tools`) and Android reachable on adb, as
for macros.

## Macros

First time: press **Set up**. Android asks to allow debugging from this computer:
tick **Always allow** and press **Allow**, press **Set up** again, then restart
Android once. After that, **Record** works whenever Android runs. The first
playback of each Android session asks for your password once.

A macro replays raw clicks at fixed positions and knows nothing about what is on
screen, so start it from the same screen and leave Android's window size alone.
Mouse wheel scrolling and hovering are not recorded. Games may treat macros as
automation and ban for it, online ones above all.

What this changes in Android, and how to undo it:

- **Debugging access**: this computer can use `adb` on Android as a normal shell
  user. Revoke it in Android's developer options.
- **Input log**: `persist.log.tag.InputDispatcherInboundEvent` makes Android log
  every input event, typing included, to its in-memory log, for as long as the
  setting stays on. Apps cannot read that log. Turn it off with
  `adb shell setprop persist.log.tag.InputDispatcherInboundEvent ""`, then
  restart Android.

Macros live as JSON in `~/.local/share/andromarchy/macros`. One recorded with
**Keyboard** on holds every key you pressed, passwords included.

## Install

```bash
omarchy plugin add https://github.com/dedeanth/andromarchy.git --enable --yes
```

Andromarchy lands in the right section of the bar.

## Remove

```bash
omarchy plugin disable io.github.dedeanth.andromarchy
omarchy plugin remove io.github.dedeanth.andromarchy
```

Andromarchy changes nothing on its own. The Waydroid properties you set from the
panel stay in Waydroid; reset them with `waydroid prop set <key> ""`.

## Settings

| Key | Default | Meaning |
|---|---|---|
| `waydroidScriptDir` | `~/.local/share/waydroid_script` | waydroid_script checkout used to reinstall libhoudini |
| `readmePath` | empty | Optional notes file of your own, opened from the panel |

## Permissions

Everything runs as your user except four actions, which ask for your password
through pkexec every time:

- **Open** / **Container off**, only when the container has to change state or
  a built-in binder's nodes are not ready, run
  `systemctl start|stop waydroid-container.service`; before starting, Open
  creates the three binder nodes in binderfs with mode `0666` (skipped when the
  `binder_linux` module provides binder);
- **Check** (network) runs `waydroid shell` to look inside Android;
- **Play** (macro), the first time in each Android session, runs `waydroid shell`
  to give Android's input pipes (`/dev/input/wl_*_events`) to the `shell` group,
  mode `0660`, so playback can write to them over adb;
- **Reinstall** (libhoudini) runs waydroid_script, which writes into the
  Waydroid images.

All four live in `andromarchy-root.sh`. Nothing runs as root without that prompt.

## Files

- `Andromarchy.qml` — the widget and its panel
- `andromarchy.sh` — user-side backend; every command answers in one line of JSON
- `andromarchy-macro.py` — records and plays macros; every command answers in one line of JSON
- `andromarchy-tap.sh` — a finger tap under the mouse pointer, for a key binding
- `andromarchy-root.sh` — the root actions, run through pkexec

## IPC

```bash
omarchy-shell andromarchy toggle   # also open, close, start, stop, status, macroRecord, macroStop
omarchy-shell andromarchy macroPlay "My macro"
```

## License

MIT, see [LICENSE](LICENSE).
