# Macra

## Play GTA VI in 60fps on Mac

Macra streams the game from your Xbox and adds an extra frame between the real ones, so a game that runs at 30 frames per second is shown at 60. It is a Mac alternative to [Veyra](https://github.com/Likely7/Veyra-NRVideo), which does this on Windows.

It has Xbox Cloud Gaming and Xbox Remote Play built in, works with a capture card, and can record your gameplay to a video file.

![Macra playing a clip with extra frames on](docs/playing.png)

> **Status: early and experimental.** It was built and tested on one M1 MacBook Air. Read [What to expect](#what-to-expect) before you rely on it.

## What you need

- A Mac with Apple silicon (M1 or newer). Intel Macs will not work.
- macOS 26 or newer.
- One of:
  - an Xbox Game Pass subscription that includes Cloud Gaming, or
  - your own Xbox with remote features turned on, or
  - a USB capture card with your console plugged into it.
- Keep the Mac plugged in while you play.

## Install

1. Download **Macra.zip** from the [latest release](../../releases/latest).
2. Unzip it and drag **Macra** into your Applications folder.
3. Open it. The first time, macOS will refuse because the app is not from the App Store:
   - open **System Settings › Privacy & Security**, scroll down, and click **Open Anyway** next to the message about Macra, then open it again.

Prefer to build it yourself? See [Build from source](#build-from-source).

## Permissions macOS will ask for

| Permission | Why | When |
|---|---|---|
| Screen & System Audio Recording | Macra reads the game picture from its **own** window to make the extra frames, and to record. It does not look at other apps. | The first time extra frames start |
| Camera and Microphone | macOS files capture cards under "camera" and their sound under "microphone". | Only if you use a capture card |

After allowing Screen Recording, quit Macra and open it again.

## How to use it

![Macra's start screen](docs/start-screen.png)

Pick where to play:

- **Xbox Cloud Gaming** – opens Microsoft's cloud gaming site inside Macra. Sign in as you would in a browser.
- **My Xbox** – Remote Play from your own console.
- **Capture card** – your console plugged into a capture card by HDMI. This is the lowest-delay way to play.
- **Browser** – any website with video, such as YouTube. *Fill player* enlarges the video over the whole player.
- **Video file** – try Macra on any video without a console.

Start your game. Macra notices the game picture by itself and starts adding frames. The strip along the bottom shows what is happening:

- **Game** – frames per second the game is producing
- **On screen** – frames per second Macra is showing
- **Added delay** – how much later you see a frame because of Macra
- **Frame time** – how long each extra frame takes to make

If Macra does not notice the game, the strip says "Waiting for the game to start" with a **Start anyway** button.

### Settings (right-hand panel)

| Setting | What it does |
|---|---|
| **Extra frames** | The main switch. Off shows the original picture untouched. |
| **Low lag / Smoothest** | *Low lag* shows each real frame straight away and guesses the next half-step. *Smoothest* waits for the next real frame and builds the one in between: cleaner, but your controls respond later. |
| **Game speed** | *Auto* works out whether the game runs at 30 or 60. Set *30* or *60* yourself if it gets it wrong. Remembered per source. |
| **AutoPilot** | Watches how long extra frames take and how hot the Mac is. Lowers their quality a step when the Mac can't keep up, and raises it again after a calm spell. |
| **Performance boost** | Keeps the Mac's chips at full speed so extra frames are ready in time. Uses more battery. Leave it on. |
| **Performance overlay** | Shows frame rates, time per frame (and how much of it is graphics-chip work), delay, late and dropped frames, processor, graphics, memory and heat on the picture, with a graph of the last 60 seconds. |
| **Controller** | See below. |
| **Picture** | Sharpness, brightness, contrast, colour, vibrance, gamma and colour temperature. Applies while extra frames are on, or with a capture card, and is included in recordings. |
| **HUD protection** | Keeps still things such as the minimap, health bar and text exactly as the game drew them. |
| **Higher stream quality** | Experimental. Asks Xbox to send more data per second, which is what most reduces blockiness. Takes effect when the page reloads; needs a fast, steady connection. |
| **Use the cleaner copy** | A stream sends each game frame twice and the second copy is the cleaner one. Macra uses it as the basis for the next extra frame and, in *Smoothest*, shows it in place of the first. |

### Controller

- **Through Macra** – connect your controller to the Mac by Bluetooth or USB. Works for Cloud Gaming and My Xbox, from anywhere.
- **Through console** – leave your controller paired to your Xbox. Button presses go straight to the console instead of over the network, so this is the quickest. Only for My Xbox, and only within reach of the console.

Cloud Gaming always goes through Macra. With a capture card the controller is always on the console.

### Full screen and recording

- **Full screen** fills the screen with the player. Press **Escape** to get the panels back.
- **Record** saves the game with its sound as a 1080p MP4 in **Movies › Macra**. The file can be uploaded to YouTube as it is. Recording takes the frames Macra is already showing, so it does not slow the game down, and the Picture settings are included. In full screen, move the mouse and a small bar with the Record button appears for a few seconds.

### Shortcuts

| Keys | Action |
|---|---|
| Control-Command-F | Full-screen player |
| Escape | Leave full screen |
| Command-G | Extra frames on or off |
| Shift-Command-R | Start or stop recording |
| Shift-Command-P | Performance overlay on or off |
| Command-R | Reload the page |

## What to expect

**It looks smoother. It does not respond faster.** The game still reads your controller and moves the world 30 times a second. Macra fills in what you see between those moments; it cannot make the game react more often. A 30 fps game through Macra will look closer to 60 than it feels.

**It adds some delay.** Measured on an M1 MacBook Air:

| | Added delay |
|---|---|
| Extra frames off | none (you see the stream directly) |
| Low lag | about 27 ms |
| Smoothest | about 60 ms |

(Measured with a 30 fps video in the built-in browser. Both styles held 59–60 fps on screen in that test; a live stream will vary more.)

**The extra frames are guesses.** In *Low lag*, thin or very fast objects can look less smooth than the rest of the picture, and things rushing past the edge of the screen can smear. *Smoothest* is cleaner but can still blur very fast motion.

**Picture quality is set mostly by the stream.** In tests, doubling a stream's bitrate improved the picture about eight times more than anything done to it afterwards. Deblocking and denoising filters did not bring it closer to the original, and strong sharpening made compression marks worse, so Macra's sharpening is deliberately gentle.

**The output is 60 fps.** 120 fps is not supported.

**It needs the whole Mac.** On an M1, each extra frame takes about 10 ms when the Mac is free. If macOS is busy with something else (it sometimes scans your photo library in the background while plugged in), that can double or triple and Macra will fall short of 60.

### What has and hasn't been tested

| Tested | Not tested yet |
|---|---|
| Signing in to Xbox inside Macra | A real capture card (the code is there, no card was available) |
| Remote Play from an Xbox, 1080p | Xbox Cloud Gaming with a game running |
| GTA 6 over Remote Play | Any Mac other than an M1 MacBook Air |
| Controller through Macra and through console | Recording a live Xbox stream (recording was tested with a video file) |
| Windowed and full-screen play with a video file | |

On the M1 MacBook Air, GTA 6 over Remote Play with *Game speed* set to 30 read 30 fps in and 56–60 fps on screen, at about 10 ms per extra frame. The steadier frame timing added in 0.1.2 has so far only been measured with video, not on a live Xbox stream.

### Known issues

- With AutoPilot off, *Smoothest* at full quality adds about 90 ms of delay on an M1; AutoPilot's lighter setting keeps it near 60 ms.
- The first minute after installing a new build can be slow while macOS checks the app.
- Over a long session on a fanless Mac the time per extra frame creeps up (heat), and the on-screen rate drops a little.
- With Extra frames off on an Xbox page, recording falls back to capturing the screen, which is heavier.
- 120 fps output and HDR are not supported.
- Voice chat does not work: the Xbox page is not given the microphone.
- Capturing another app's window is only available from the command line (see below).

## Troubleshooting

**My console isn't listed under My Xbox.** On the console: Settings › Devices & connections › Remote features, tick *Enable remote features*, and set the power option to *Sleep*. Sign in with the same Microsoft account in Macra.

**The controller does nothing.**
- Check the Controller setting. On *Through console*, Macra deliberately ignores controllers connected to the Mac. Switch to *Through Macra* and click *Reload page to apply*.
- The controller must be in a mode the Mac understands. Third-party pads often have several modes; pick the one for iOS/Mac. A GuliKit Zen Pro, for example, needs its Android/iOS mode and then appears as "Xbox Wireless Controller".

**"Game" reads 60 on a 30 fps game.** Set *Game speed* to *30*.

**It says "Waiting for the game to start" while the game is running.** Click *Start anyway*.

**It's choppy or the numbers are low.** Plug the Mac in, turn on *Performance boost*, try *Low lag*, close other apps, and give the Mac a few minutes if it has just been plugged in or woken up.

**Macra needs permission to record the screen.** Allow it in System Settings › Privacy & Security › Screen & System Audio Recording, then quit and reopen Macra.

## How it works

1. The game plays in a built-in browser (or arrives from a capture card).
2. Macra reads just the game picture from its own window, 60 times a second, and works out which pictures are new: a 30 fps game arrives as 60 pictures, every second one a near-copy.
3. For each new picture it makes one extra frame using Apple's on-device frame-interpolation model (VideoToolbox) at reduced size, then rebuilds the result at full 1080p from the real frames with its own GPU code. Still areas such as the HUD are passed through untouched, and anything it is unsure about is left exactly as in the real frame.
4. The result is drawn in a layer placed exactly over the original picture. That layer ignores the mouse and never takes focus, so the browser underneath keeps your keyboard and controller.

Everything runs on your Mac. Macra does not send your picture, sound or account details anywhere; signing in happens on Microsoft's own page.

## How it compares with Veyra

| | Veyra (Windows) | Macra (Mac) |
|---|---|---|
| Extra frames | Yes, up to 120 fps and beyond | Yes, 30 → 60 fps |
| Sharpening / upscaling / denoise | AI super resolution and denoise | Sharpness, brightness, contrast, colour, vibrance, gamma, temperature |
| HDR | Yes | No |
| Xbox streaming | Yes | Yes (Cloud Gaming and Remote Play) |
| PlayStation and PC streaming | Yes | No |
| Capture card | Yes | Yes (untested) |
| Recording | Yes | Yes |
| Hardware | NVIDIA / AMD graphics card | Any Apple silicon Mac |

Macra is a separate project written from scratch. It shares no code with Veyra.

## Build from source

You need Apple's Command Line Tools (`xcode-select --install`). Xcode itself is not required.

```sh
git clone https://github.com/lightninxg/Macra.git
cd Macra
./scripts/make-app.sh      # builds Macra.app in this folder
open Macra.app
```

### For developers

- `Sources/MacraCore` – the frame-generation engine (Metal kernels, VideoToolbox sessions, the generation pipelines).
- `Sources/Macra` – the app.
- `Sources/macra-eval` – scores each pipeline against real 60 fps footage: `swift run -c release macra-eval <clip.mp4>`. Even frames play the part of the 30 fps game and the generated frame is compared with the real odd one.
- `bench/` – the first experiments that measured what Apple's model can do on an M1.

Command-line options of the app, mostly for testing:

```
Macra --open <url or video file>     go straight to a page or a video
Macra --window "<text>"              bare-bones mode: capture another app's window and overlay it full screen
Macra --display                      bare-bones mode: capture the whole display
Macra --file clip.mp4                bare-bones mode: play a 60 fps file as if it were a 30 fps game
  --mode off|predict|fast|guided|tiles   --no-boost   --windowed   --seconds n   --log <file>
```

## Credits and notices

- Not affiliated with, endorsed by or sponsored by Microsoft, Xbox, Rockstar Games or the Veyra project. Xbox, Game Pass and GTA are trademarks of their owners. Use of Xbox Cloud Gaming and Remote Play is subject to Microsoft's terms.
- The look of the app is original artwork drawn in code.
- The screenshot above shows a frame from *Big Buck Bunny*, © Blender Foundation, [peach.blender.org](https://peach.blender.org), licensed CC BY 3.0.
- Frame interpolation uses Apple's VideoToolbox, part of macOS.

## Licence

[MIT](LICENSE). Use it, change it and share it; keep the credit.
