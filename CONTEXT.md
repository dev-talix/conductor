# Conductor

A macOS menu bar app that turns a webcam view of your hands into mouse and keyboard input. This glossary names the concepts the code and the docs share.

## Language

**Hand pose**:
The 21 landmarks Vision reports for one hand in one camera frame, with a confidence per landmark.
_Avoid_: skeleton, observation

**Face pose**:
The face box, head angles (roll, yaw, pitch), and eye landmarks Vision reports for the user's face in one camera frame.
_Avoid_: eye tracking (we measure the head and estimate the eyes), gaze (that is the estimate, not the data)

**Pointer**:
The landmark the cursor follows (the index knuckle). A pointer sample is where it is in one frame.
_Avoid_: fingertip, hand position

**Trigger**:
Something a hand can do that Conductor detects: a pinch, a fist, the two-finger pose, both hands pinched, a swipe.
_Avoid_: gesture (when a specific detectable thing is meant), event

**Trigger reading**:
One trigger read from one frame: the number it's decided on and whether it could start with the current thresholds. Holds, hysteresis and which trigger wins come on top, in the recognizer. The gesture check scores trigger readings.
_Avoid_: detection (that includes the holds), recognition

**Action**:
What a trigger does when bound: click or drag, double click, right click, middle click, sticky drag, clutch, scroll, scroll mode, zoom, action bar, Dictation, on-screen keyboard, Mission Control, Undo/Copy/Paste/Escape/Return, a custom shortcut, hold a key, pause or resume, switch display, or nothing.
_Avoid_: binding (that is the trigger-to-action pair), command

**Gesture map**:
Which action each trigger does. Everywhere bindings plus per-app profiles.
_Avoid_: key map, mapping

**Control**:
Whether hand movement is allowed to move the cursor at all. Taken with the ready pose, handed back after the hand is gone for a while, independent of pause.
_Avoid_: tracking (that is the camera being on), engaged

**Ready pose**:
A flat open hand held still, the trigger that takes control.
_Avoid_: activation gesture

**Pause**:
A state in which input is suppressed while the camera keeps running, entered and left by a trigger bound to pause or resume.
_Avoid_: stop (that is the camera turning off), tracking off

**Control box**:
The part of the camera frame that maps onto the screen. Automatic from screen layout, camera position, and how big the hand looks (how far away the user sits), or measured by calibration or drawn in the preview. A measured or drawn box has to fit inside the frame's margins.
_Avoid_: active area, region of interest

**Calibration**:
Measuring the control box from the area the hand actually reaches while tracing it for a few seconds.
_Avoid_: setup, training

**Look calibration**:
Following a dot around each display's corners so Conductor learns the head angles for each screen.
_Avoid_: gaze calibration, eye calibration

**Look model**:
The average head angle and its spread for each display, one pass per sitting distance, that look calibration saves.
_Avoid_: gaze model

**Separation**:
How far apart two displays' average head angles are, measured in how much the head wanders on each. Decides whether a look calibration is clear, weak, or refused.
_Avoid_: accuracy, confidence

**Switch display**:
The action that moves the control box to another display by hand: the one pointed at on the pointing sign, the next one otherwise. Overrides the look pick until the head has turned elsewhere for a dwell.
_Avoid_: next screen, display override

**Pointing sign**:
Index finger straight, thumb out, the other three curled, held briefly. The thumb out separates it from a relaxed pointing hand. The index finger's direction, up, down, left or right as the user sees it, goes with the trigger.
_Avoid_: finger gun, L shape, point (on its own; a relaxed pointing hand is not the sign)

**Frame pipeline**:
Everything that happens to one camera frame after hand detection, ending in the cursor position and the input commands to post.
_Avoid_: engine (that is the camera, clock, and publishing adapter around it), processing loop

**Input command**:
One thing to post to macOS: a cursor move, a button, a key, a scroll, or a release of everything held.
_Avoid_: event, CGEvent

**Glide**:
The cursor's movement between two of the pipeline's positions, spread over the frame that follows at a trackpad's rate, so a 30 fps camera doesn't show as 30 jumps a second.
_Avoid_: interpolation, animation, easing

**Scroll policy**:
The rules that turn what a scroll trigger measured (palm travel, or the lever's offset from neutral) into wheel pixels. They set the lever's rate, keep a flick coasting, start a cruise, and decide what ends either.
_Avoid_: momentum scroller, inertia

**Scroll lever**:
Scrolling at a rate set by how far the knuckles sit above or below neutral, with a small dead zone around it. Held scroll triggers use it by default (the scroll style "lever"), and scroll mode always does. The other scroll style, "travel", moves the page by the hand's movement instead and can coast.
_Avoid_: rate control, joystick scrolling

**Scroll mode**:
A state, switched on and off by a trigger bound to it, in which the relaxed hand works the scroll lever and no other trigger fires. A fist held for a moment also switches it off, for when the switch trigger won't read.
_Avoid_: command mode, scroll lock

**Neutral**:
Where the knuckles were when a scroll trigger engaged, or where they settle just after scroll mode starts. The scroll lever measures from it.
_Avoid_: center, origin

**Momentum**:
Scrolling that continues after the hand lets go mid-flick and slows to a stop.
_Avoid_: inertia, kinetic scrolling

**Cruise**:
Scrolling that continues at a steady speed after a held scroll lever, run one way long enough to arm it, lets go by opening the hand. It doesn't slow down; a fist, a click, a pause, or a hand raised after time away ends it.
_Avoid_: auto-scroll, cruise control, momentum (that slows to a stop)

**Carried wrist**:
A wrist Vision lost off the edge of the picture, put back where it last sat from the index knuckle so the hand pose stays usable for a short while. Logged with confidence 0.
_Avoid_: estimated wrist, predicted wrist

**Stall**:
The camera not delivering frames for a second while tracking is on. Releases held input without giving up control.
_Avoid_: freeze, lag (that is what the user feels)

**Hand map**:
The small always-on-top picture of the control box and the pointer, for finding the box without the preview.
_Avoid_: overlay, HUD

**Gesture log**:
The opt-in per-frame record of hand poses, measurements, and what the pipeline did, written locally when diagnostic recording is turned on in Settings > Data and uploaded only when uploads are explicitly enabled. Both are off by default.
_Avoid_: telemetry, analytics

**Recording**:
A finished gesture log, or a gesture check report, as a file: what the upload sends and the bucket keeps, one per install ID.
_Avoid_: telemetry, analytics, event, session

**Gesture check**:
Walking every trigger for each hand, made then rested, and scoring how cleanly the current threshold reads it: clear, weak, or refused. Offers **Apply to Settings** to save gap-safe per-user thresholds into `TrackingThresholds`, or closes without changing settings.
_Avoid_: training

**Target magnetism**:
Background macOS Accessibility hit-testing (on a utility queue with a 40 ms IPC timeout) that gently steadies slow cursor movement over compact buttons, links, checkboxes, and window controls while suspending during drags, dead zones, text fields, and fast moves.
_Avoid_: auto-aim, sticky cursor

**Sticky drag**:
Toggling the left mouse button down (`dragLock`) so the user can drag with a relaxed open hand and tap or dwell again to drop, without holding a pinch.
_Avoid_: drag mode, lock click

**Action bar**:
The non-activating floating strip (`ActionPalette`) giving one-tap or dwell access to Click, 2×, Right click, Sticky drag, Scroll mode, Dictation, On-screen keyboard, Undo, and Pause without stealing keyboard focus from the frontmost app.
_Avoid_: toolbar, dock

**Hot-corner pause**:
Pushing the hand slightly past a chosen corner of the control box for 0.8 seconds to pause or resume hand control completely hands-free without overlapping screen menu bars or window controls.
_Avoid_: screen corner

**Accessibility profile**:
One of the goal-oriented presets (`Standard`, `No-Pinch / Dwell`, `Tremor / Steady`, `Low-Effort / RSI`, `Bigger movements`) offered in the Setup Assistant and Settings > Hands.
_Avoid_: mode, theme
