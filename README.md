# OpenDive

OpenDive is a Mac app that sees your screen and uses the pointer and keyboard for you. You choose the model that does the thinking.

Press Control-Space, type or say what you want, and watch it work. Press Escape twice to stop it.

![The practice window, where you can try it without changing anything](docs/images/practice.png)

**Status: early.** I built it to use and test on my own Mac. It clicks on real things, so start with the practice window.

## What it does

- Watches one display as live video, and gives the model the frames that show a change.
- Runs each step the moment the model finishes writing that line. Long text is typed while the model is still writing it.
- Finds buttons by name, so a small error in position doesn't turn into a click on the wrong thing.
- Draws on the screen. It can circle a button, label it, write by hand, or put up a panel you can drag.
- Listens and talks. Your Mac turns speech into text, so your voice never leaves it.
- Keeps tasks, notes and a memory you can read and edit.
- Waits when you touch the mouse or keyboard.

[docs/features.md](docs/features.md) lists every feature, including the ones that are only partly done.

## Models

| Kind | What you need |
|---|---|
| Any service with an OpenAI-compatible API | Its address and a key. The key goes in your Keychain. |
| A model on this Mac | [oMLX](https://github.com/jundot/omlx) and a model that can read pictures. Load and unload it from the menu. |
| Codex | The Codex command line, signed in. |

The model has to accept pictures. I ran the four jobs in the practice window with three models on a 32 GB MacBook Air:

| Model | Finished | Time for each job |
|---|---|---|
| DeepSeek V4.1 Flash, hosted, one round | 4 of 4 | 2.5 to 10 seconds |
| SubQ Savant 1.4, hosted, one round | 4 of 4 | 9 to 29 seconds |
| Qwen4 35B at 2.5 bits, on the Mac, three rounds | 11 of 12 | 33 to 77 seconds |

I measured DeepSeek before OpenDive used tool calls, and the other two after. In the round Qwen missed, it set the volume to 68 when asked for about 70, then kept trying until OpenDive stopped it. Those rounds came after hours of constant use, and the Air has no fan. In a separate test with made-up pictures, the same reply took 3.6 seconds at first and about 6 after five minutes without a break.

The small local model also gets harder jobs wrong. Asked for 15% of 360, it pressed the buttons for a different sum.

## What leaves your Mac

While a job runs, pictures of your screen go to the model you selected. If that is a hosted service, the service sees your screen. A local model keeps everything on the Mac.

OpenDive leaves private browser windows out of those pictures, and any app you add in Settings > Screen. It finds private windows by the English words in their titles, such as "(Incognito)".

It saves your requests, the replies and the steps in `~/Library/Application Support/OpenDive`, and a log in `~/Library/Logs/OpenDive`. It never saves pictures, unless you turn on recording. Nothing is collected.

## Safety

Safety checks are **off by default** while the app is in development. Settings > Safety has two other modes. One asks you before a risky step, such as clicking Delete or Send. The other lets a model judge the step first and asks you when it objects.

## Build

You need a Mac with Apple silicon, macOS 26 and Xcode 26 or later.

```sh
./build.sh   # makes OpenDive.app
./test.sh    # runs the tests, which never touch your screen or mouse
```

The first launch asks for Screen Recording, Accessibility and, if you want to talk to it, Microphone. macOS ties these to the signing certificate. With an Apple Development certificate in your Keychain they survive a rebuild. Without one you have to allow them again each time.

## How the code is laid out

Everything is in `Sources`, with no packages to install.

| Part | Files |
|---|---|
| The loop: look, ask, act, look again | `Session`, `Instructions` |
| What the model can do, and reading what it wrote | `Tools`, `ActionParser`, `Action`, `Marks` |
| Seeing | `ScreenFeed`, `Controls`, `WindowOrder` |
| Acting | `Runner`, `Desktop`, `Keyboard`, `InputWatch`, `AgentPointer` |
| Models | `Connection`, `Engine`, `LocalServer`, `CodexEngine` |
| Tasks, notes and history | `WorkStore`, `WorkCommands`, `Patch`, `Database` |
| What you see | `Composer`, `Bloom`, `Overlay`, `Settings`, `LogWindow`, `Notes`, `Practice`, `Welcome` |
