# OpenDive

A Mac assistant that sees your screen and uses the pointer and keyboard for you, running on the model you choose.

Type or speak a request. OpenDive watches the screen as live frames, asks your model what to do next, and carries out the steps while you watch. Stop it at any time.

**Status: early development.** Nothing here is ready for daily use yet.

## Models

You bring the model. OpenDive talks to any OpenAI-compatible endpoint, a local model on this Mac, or the Codex command line.

## Build

Needs macOS 26 and Xcode 26 or later.

```sh
./build.sh   # builds OpenDive.app
./test.sh    # runs the tests
```
