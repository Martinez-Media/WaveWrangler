# Mixer and production listening

Press **Play** to hear the production mix. There is no listening mode to
choose. If a required Primary, alignment or effect is unavailable, WaveWrangler
reports the problem rather than silently playing unprocessed recordings.
To inspect a recording separately, use recording **Solo**. Clear it before
judging the finished mix.

![Speaker and Audio Track strips, insert slots, and the Master strip](../assets/screenshots/mixer.png)

## Show or detach the mixer

Choose **View > Show Mixer** or the mixer control in the workspace.
Review, Mixer, Alignment, and Recordings & Speakers share the resizable bottom pane. **Detach mixer** or
**View > Pop Out Mixer** opens a native mixer window; **Reattach** returns it
to the editor. Option-clicking the toolbar's Mixer control uses the opposite
of the default placement.

In **Settings > Workspace**, enable **Open workspaces in separate windows**
to use separate windows by default. Opening an existing window focuses it rather
than creating another. Option-click docks the mixer when separate windows are
the default, and detaches it when docking is the default. Changing the preference
leaves open panels where they are.

Each editor owns its mixer window and transport binding. Opening the mixer does
not start playback or change recording preview choices. Closing its originating
episode editor also closes the mixer and effect editors.

## Balance speakers and Master

There are strips for assigned speakers and supplemental Audio Tracks, plus a
pinned **Master** strip. The speaker's chosen **Primary** and channel identify
its input. Backups are not automatically mixed in.

**Input gain (dB)** is shared with the Recording inspector and precedes inserts.
It also affects recording previews, but does not change original media,
measured waveform data, or the input used for alignment and transcription.
Replacing a Primary uses the replacement recording/channel's own input gain;
the speaker's inserts, fader, and pan remain speaker settings.

Use the speaker fader and pan to balance the processed signal. Supplemental
Audio Tracks have their own inserts, output fader, and stereo **Balance**.
Master processing and output gain control the combined mix. These edits use
normal show Save and Undo/Redo. Recording previews bypass production controls.

## Auto Input Gain

Click a speaker strip's input-information button and expand **Auto Input Gain**,
or use the Recording inspector, then choose **Analyze and Set Input Gain**.
It analyzes that speaker's Primary channel locally and sets its input gain using
pause-gated RMS and an estimated true-peak ceiling.

This is a fixed gain adjustment, not compression, a limiter, or export loudness
normalization. A peak ceiling can prevent reaching the requested RMS target.
Use **Target Level Settings** to change the target; Undo restores the previous
gain. Analyze speakers individually and listen to the result.

## Audio Unit effects

Use **Add** to insert an Audio Unit, then **Open Editor** for its vendor interface
when available or the generic parameter editor otherwise. Insert actions support
ordering, bypass, and removal. Missing or unsupported units stay visible with
their saved state and an error rather than being silently omitted.

Compatibility is unit-specific. The current processing path uses mono speaker
inserts and a 48 kHz stereo Master/output; it is not a promise that every installed
Audio Unit works. Supplemental Audio Track inserts process a stereo clip sum.

Close effect editors before changing source or timing assignments. Save,
Undo/Redo, restart, and close capture native effect state. If capture is refused,
retry or use the explicitly confirmed discard choice; an open vendor editor is
not evidence that its latest state has been saved.

## Listening versus delivery

**Production Mix** includes production Primaries, saved cuts and speaker mute regions,
supplemental Audio Clips and fades, speaker processing, and Master processing.
It follows Episode Start/End and any enabled speaker-boundary restriction.
After a cut, the mixer can reuse compatible effects without reloading them.
It resets their playback history so sound from the previous pass does not
carry into the new audition. **Preparing playback** appears only if the mix
still needs preparation after one second. You can press Stop immediately.

Playback can reuse unchanged audio after a cut. Each Play checks
access again. If a required recording changes or becomes unavailable during
playback, WaveWrangler stops rather than continuing with an old copy.

Mixer **Solo/Mute** is temporary production listening, not a saved export choice
or a source-role change. Use saved [speaker mute regions](transcription-and-editing.md#mute-only-one-speaker)
for an intentional region edit.

Recording **Solo** and the **Primaries** and **Backups** listening presets
show **Solo Preview**. Press Play to hear those recordings without production
inserts or faders. Stop ends playback; clear Solo to return to the mix.
Automatic choices after alignment do not start a preview. Soloing one untimed
recording plays its original source time without applying alignment or cuts.
Hearing removed audio is also a preview. **Hear edited join** plays the mix.

Monitoring is buffered, not live microphone monitoring or zero-latency
processing. Meters describe prepared digital audio, not acoustic output.
The held-peak reset button exposes the retained sample peak in dBFS and whether
clipping is latched, or explicitly reports no held measurement. Reset clears the
held measurement and clipping latch; meter updates do not make continuous
announcements. Text and readouts follow the app text size, with wider strips
and scrolling rather than smaller selected text.
For a delivery review, also inspect the [export](export.md) and its report.

## Reuse a mixer strip

Open **Presets** on a speaker strip or **Master**, then choose **Save Current
Strip…**. The show saves the fader, speaker pan, and ordered Audio Unit chain
with its settings and bypass states. Recording assignments, source input gain,
and Solo/Mute are not included.

Choose a saved preset to replace that strip in one undoable edit. Use
**Default for New Episodes** to have new episodes inherit Master settings and
to apply a speaker’s settings when that speaker is added. Existing mixes do
not change. **Delete Preset** removes the saved preset, not any applied strip.
If an Audio Unit is missing, manual recall refuses and names it;
inherited chains keep their full settings and show a warning in the mixer.

[User guide](README.md)
