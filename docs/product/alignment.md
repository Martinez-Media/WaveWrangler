# Alignment

Alignment puts separately recorded speakers on a shared clock. It does not
rewrite the original media, and analysis never accepts its own proposal.

![Speaker waveforms alongside recorder groups and timing controls](../assets/screenshots/alignment-review.png)

## Before analyzing

**Alignment** and **Recordings & Speakers** are nonmodal working views in the
resizable bottom panel. Use the workspace buttons or bottom tabs to switch tools.
Option-click uses the opposite of **Settings > Workspace > Open workspaces in
separate windows**: detach when docking is the default, or dock when separate
windows are the default. **Reattach**
returns the tool to the editor. The right inspector contains **Selection**
details or **Episode** metadata; opening a working view does not open the inspector.

In **Recordings & Speakers**, check recorder groups, recording segments, speaker
assignments, Primary choices, and channels. Resolve unavailable or changed
sources first. Automatic matching needs shared audio from the same speaker,
not unrelated voices mixed together.

Choose **Use as Timing Reference** when you want a particular recorder to be
the reference for the next **Align Tracks** run. Selecting it does not move
audio or replace current accepted timing. A replacement reference requires
explicit acceptance and can reset downstream work; inspect the warning.

## Review automatic proposals

Open the timeline control bar's **More** menu and choose **Align Tracks** to
analyze eligible recordings and inspect **Review Tracks Alignment**. For one
recording, choose **Quick Match** to look near the beginning for an early shared
sound. Preview the offset, then choose **Apply Offset Only** to move the recorder
segment at original speed. Later timing is not verified by Quick Match.
Analysis progress and results appear below the timeline, without scrolling to
the end of the track list.

Choose **Deeper Review** from the recording or its result to check more of the
overlap. **Review Offset and Steady Drift** defaults to **Offset only**; choose
**Steady drift correction** explicitly to apply the measured rate.
**Find Offset with Adaptive Analysis** uses the detailed matcher to suggest
one shift at original speed. It reports disagreement rather than proposing a
shift when the measured passages are too far apart.
**Review Adaptive Timing for This File** is separate and proposes variable
timing only for the selected file. To preserve a hardware recording's speed,
place it first using an offset and then select the backup as the adaptive target
if the hardware recording is available as its timed speaker match.

If a result needs a multichannel assignment, the review names the recording.
In **Recordings & Speakers**, select that recording, turn off **Unknown** under
**Channel**, and choose the channel containing the assigned speaker's voice.
If the matching recording is on another recorder that is not yet aligned,
accept that recorder's timing first, then run **Align Tracks** again.

Measured offset/rate proposals describe supported intervals, not a probability
that an entire recording is correct. Preview the proposed waveform, compare
the same events in the recordings, and listen.

**Accept measured interval** applies only the measured interval. Audio outside
it remains unplaced. **Extend to whole recording segment** is a separate,
warned extrapolation into unmeasured audio, not additional evidence.

Silence, repetitive sound, insufficient overlap, inconsistent delays, or a
recorder restart can prevent a useful match. Try a different shared speaker or
use manual timing. Microphone distance can also resemble a timing offset.

## Adaptive file timing

When one offset/rate cannot explain changing delay, batch **Align Tracks** can
propose experimental adaptive timing. For a selected file, request it explicitly
through **Deeper Review**.

The preview distinguishes locally supported timing runs from uncertain gaps
and ends. **Accept file timing and retain all audio** keeps unmatched audio using
estimated interpolation or extrapolation. Purple question marks mark estimates;
they are not verified synchronization.

Accepted adaptive timing uses pitch-preserving playback and affects all channels
of that file, not sibling files in its recorder group. Acceptance refuses
unsupported playback rates rather than silently dropping audio. Remove the
file-local correction before editing its recorder-group timing.

## Manual placement and anchors

**Place groups at source time** provides an initial manual placement without
acoustic analysis. For a timed recorder, drag its waveform, use the inspector's
nudges, or enter **Group move (ms)**; mapped recording segments move together.
Positive moves place the recorder later.

For matching events, mark a point on an already timed reference recording, then
use **Link to reference marker** on the same event in the target recording.
Use two pairs to fit offset and drift and choose **Apply anchors**. Staged
markers are not accepted timing until applied.

**Advanced / manual timing**, numeric timing, and **Place Anchors** support cases
where waveform matching is not practical. Treat recorder restarts as separate
segments; placement of one does not prove continuity of the next.

## Navigate and audition

Use **By recorder**, **By speaker**, **Overlay**, or **Speakers only** to inspect
the same timing in different layouts. **Normalize view** changes displayed peak
scale only. **Fit timeline**, zoom, and lane-height controls help reveal details;
**Follow Playhead** pages the visible timeline during playback.

Track headers follow the selected view. **By recorder** exposes recorder-group
controls; **By speaker** keeps speaker and explicitly labeled recording
Solo/Mute controls separate; **Overlay** keeps recording controls beside the
compared sources. **Speakers only** uses speaker-level Solo/Mute and hides
repeated filenames, assignments, and alignment controls by default. Right-click
that header for recording-specific Solo/Mute, **Recording Details**, or
**Show Alignment**.

Right-click a header and choose **Track Header Components**, or use
**Customize Control Bar and Display > Track headers**, to choose components
independently for each view. These preferences apply on this Mac, not to the
show's audio or other users. Availability/listening warnings remain visible;
alignment and position controls stay out of **Speakers only**.

Use recording **Solo** to inspect a recording instead of the production mix.
Solo an untimed recording to hear its **original source time**, without cuts or
accepted-map activation. That makes neither the recording nor its siblings
aligned. **Compare Aligned Audio** is a short reference/target listening check,
not an export.

Clear recording Solo to return to the [production mix](mixer.md). Timing edits use Save
and Undo/Redo. If analysis is blocked until the current timing is saved, choose
**Save and Verify** at the top of the **Alignment** pane. It uses the same show
save as **File > Save**. Once saving finishes, run **Align Tracks** again.
If downstream text, boundaries, or cuts become stale, review
their status instead of assuming they were retimed.

[User guide](README.md)
