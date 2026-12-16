# Features

What OpenDive does today, and where the code for each part is. **Built** means it is complete. **Partly** means something is missing, and the row says what.

Four parts pass their tests but still need a try in real use: hearing the Mac, using another Mac, a model reviewing risky steps, and dragging glass panels.

## Seeing the screen

| Feature | Status | What OpenDive does | Code |
|---|---|---|---|
| Live screen feed | Built | Captures the display all the time while it works, keeps the last few seconds in memory, and gives the model the frames that show a change. It waits for the screen to settle after a step. Apps you choose and private browser windows are left out. | `ScreenFeed`, `VideoSettings`, `WindowInfo` |
| More than one display | Built | Works on one display and adds a small picture of each other one. The model can switch. | `DisplayInfo`, `thumbnail` |
| Names and positions of controls | Partly | Reads the buttons, fields, menus and menu bar icons of the app in front, so a step can say `click "Save"`. When a step moves a button that a later step clicks, the click follows it. Reads only the front window, not the whole tree of every app, and brings an app forward to use it. | `ControlReader`, `StatusItems`, `AppFinder` |
| Hearing the Mac | Built | Turns speech the Mac plays into text, on the Mac, because most models can't take sound. | `MacSound` |
| Recording | Built | Saves a video of each job, with the microphone or the Mac's sound if you like, split by time, with the log beside it. | `RecordingSettings`, `RecordingLog` |

## Using the Mac

| Feature | Status | What OpenDive does | Code |
|---|---|---|---|
| Pointer, keyboard and system shortcuts | Built | Moves, clicks, drags, scrolls, types and presses any shortcut, including Mission Control and the like. | `Desktop`, `PointerPace`, `KeyLayout`, `SystemHotkey` |
| Tool calls | Built | Works through the tool calling every model is trained for, so the server takes care of each model's own format. There are five tools in total. Everything done on the Mac is a list of steps for one of them, and steps that few jobs need are explained only when the model asks. Servers without tool calling, and Codex, get text commands instead. | `Tool`, `ToolCall`, `CallReader` |
| Steps run as they are written | Built | Each step runs the moment it is complete, when the server sends calls bit by bit. Long text is typed while it is still being written. You can change the request halfway. | `StepReader`, `ActionReader`, `ActionParser`, `Action` |
| Giving way to you | Built | Waits while you use the mouse or keyboard, stays out of password fields, and refuses steps planned before you clicked. A click that lands in another app, or opens a menu that wasn't in the picture, ends that plan. | `InputWatch`, `QuietPeriods`, `OwnInput` |
| A pause before a click | Built | The model can announce a click with a countdown that you can skip or cancel. | `PendingClick`, `PendingClickView` |
| Its own pointer | Built | Draws its own arrow, rings or flower, which can turn, and gives your pointer back afterwards. | `AgentPointer`, `PointerStyle`, `ArrowShape` |
| Showing the current step | Built | Optional line on screen with the step being done. | `showsSteps` |
| Another Mac | Partly | Two paired Macs running OpenDive: this one thinks, the other is used. Encrypted, off until you turn it on. There is no window that shows the other screen live. | `RemoteHost`, `RemoteHands`, `PairingCode`, `RemoteFinder` |

## Drawing

| Feature | Status | What OpenDive does | Code |
|---|---|---|---|
| Marks on the screen | Built | Boxes, circles, arrows, lines and labels, on the screen or in a canvas window. They move with the window they were made on and hide when it does. | `Mark`, `Board`, `Surfaces`, `CanvasView` |
| Pens and writing | Built | Seven pens, an eraser and handwriting that appear at a natural pace. Strokes can be selected, copied, cut and pasted. | `InkAction`, `InkTool`, `DrawingSettings` |
| Glass panels | Built | Panels with text that you can drag and close. | `PlatterView`, `TextStyle` |

## Planning and memory

| Feature | Status | What OpenDive does | Code |
|---|---|---|---|
| Tasks | Built | Keeps a list of tasks with their state and why they stopped, and offers to carry on with one that was interrupted. | `WorkStore`, `WorkTask`, `TaskAction` |
| Notes and memory | Built | Notes for each task, and a memory that every conversation starts with. You can read and change them. | `FileAction`, `Patch`, `MemoryLimits`, `NotesView` |
| History | Partly | Saves every request, reply and step, and lets the model search them. Pictures are never saved, so it can't look at an old screen again. | `HistoryQuery`, `HistoryAction`, `HistoryItem`, `Database` |
| Asking you | Built | Asks when it needs something only you can know. Answers that stay true are saved, and given to the model when it asks again. | `Session`, `Tool` |
| Instructions | Built | Tells the model which commands it can use, and adds your own instructions to every request. | `Instructions` |
| Checking risky steps | Built | Off, ask you first, or let a model review the step and ask you when it objects. Off by default for now. | `RiskRules`, `SafetyReview`, `SafetyMode`, `SafetyStop` |

## Voice

| Feature | Status | What OpenDive does | Code |
|---|---|---|---|
| Talking and listening | Built | Turns speech into text on the Mac, waits for you to finish, and reads replies aloud. It stops talking when you start. | `Voice`, `Speech`, `VoiceSettings`, `CapsLockLight`, `LoudnessMeter` |

## The app

| Feature | Status | What OpenDive does | Code |
|---|---|---|---|
| The composer | Built | A glass bar with the request, status, reply, thinking level, context use and a stop button. It shrinks to a pill while it works. Arrow keys bring back earlier requests. | `ComposerView`, `ComposerPanel`, `ThinkingGauge`, `Shimmer` |
| Arriving, leaving and docking | Partly | Drops in and out, drags to the left, centre or right, swipes away, and the Dock icon turns during a job. Doesn't fold into the Dock or a side edge. | `ComposerPanel`, `DockIcon`, `Dock` |
| The flower | Built | A soft shape that moves with your voice and while it thinks. | `Bloom`, `BloomShape`, `BloomResponse`, `VoiceBars` |
| First launch and practice | Built | Permissions, a model, then things to try, with a practice window where mistakes change nothing. | `WelcomeView`, `PracticeView`, `Practice` |
| Permissions | Partly | Shows what is missing and opens the right page of System Settings. Doesn't put a guide next to that window. | `PermissionSection` |
| Settings | Built | Eleven pages, one for each part of the app. | `SettingsView`, `SettingsPage`, `Preferences` |
| Session log | Built | Everything sent, received and done, with search, filters, copying and pinning. Also written to a file. | `Log`, `LogView`, `LogNumbers` |
| Shortcuts | Built | Control-Space shows or hides it, Shift-Command-period or Escape twice stops it. You can change both. | `HotKeys`, `KeyCombo`, `ShortcutField` |
| Staying awake, finding apps, links | Built | Keeps the Mac awake during a job, opens apps by name, and makes web addresses in replies clickable. | `AppFinder`, `withLinks` |

## Models

| Feature | Status | What OpenDive does | Code |
|---|---|---|---|
| Choosing a model | Built | Any OpenAI-compatible service, a local model, or the Codex command line. Each has its own settings and keys stay in the Keychain. | `Connection`, `ChatEngine`, `LocalServer`, `CodexEngine`, `SavedKey` |
| The connection to the model | Built | Streaming requests with pictures, so steps start before the reply ends. | `EngineRequest`, `EngineEvent`, `Session` |
| Use and limits | Built | Counts tokens, speed and cost, with a cost limit for each job. | `TokenUse`, `costLimit` |
