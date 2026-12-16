# Transcription and editing

Use words to find an edit, then use the audio to decide its boundaries.
Transcription, review, and cutting are separate actions.

![Transcript and filler review beside the aligned speaker waveforms](../assets/screenshots/transcript-review.png)

## Set up local transcription

In **Settings > Transcription**, choose a model and explicitly select
**Download Model**. Selecting a model alone never starts a download. The app
verifies downloaded weights and rechecks them before transcription.

The choices are **Whisper Turbo Q5_0**, **Whisper Base English F16**,
**Whisper Small English F16**, and **Whisper Large-v3 Q5_0**. Turbo is the app's
default recommendation; a larger model is not a promise of better recognition.
Hardware, thread, and concurrent-worker settings affect subsequent jobs, not
saved transcripts or already queued work.

Downloads fetch model weights, not your audio. **Recordings and transcripts
are not uploaded for inference.** Once the selected model is available,
transcription runs locally. All choices use the app's English,
filler-preserving settings; recognition can still omit fillers or hallucinate.

## Transcribe the Primary tracks

Choose **Transcribe Tracks** in the timeline control bar's **More** menu.
Each required Primary needs a usable speaker channel, authorized source access,
and current accepted timing through the
analysis range. Muting a speaker for listening does not exempt it from readiness.
Hover the action for its current blocker when unavailable.

**Speaker In/Out** optionally limits the spoken analysis range; blank boundaries
include available aligned dialogue. Changing alignment can make explicit
boundaries stale and require review. These speaker boundaries are distinct from
the production **Episode Start/End** described in [Export](export.md).

Transcription publishes as one undoable episode update; cancellation or failed
verification does not save a partial transcript. Changing a source, Primary,
channel, timing, or other relevant input can make existing text inactive/stale
instead of silently moving it.

## Review words and fillers

Open **Transcript & Review** in the bottom pane or detach it into its own window.
Select a word or review row to locate its approximate interval on the waveform.
Double-click a row to audition its current segment.
Review follows the app's text-size setting. Use **Review Details…** to read the
selected row's full phrase, status and exact times (or the first row when none is
selected), including in a narrow pane. Its **Review interval** menu browses the
filtered reviews without moving the playhead. Footer actions remain available by Tab
and horizontal scrolling. An operation's recovery message also appears in Review
when it is detached; selecting a usable interval clears the failure.

New transcripts propose recognized filler words using the configured list
(by default `um`, `uh`, `erm`, and `er`). **Find Filler Candidates** scans current
saved text without running inference or reading recordings.
**Mark missed filler** creates a human proposal when recognition misses something.

Configure app defaults in **Settings > Transcription > Filler-word defaults**.
Use **Filler Words…** in Review to customize this show or a speaker; the same
overrides are available in Show info and Recordings & Speakers. Speaker overrides
apply throughout the show and take precedence over show words, which take
precedence over app defaults. Each override replaces the inherited list rather
than adding to it. **Use Show Defaults** / **Use App Defaults** restores inheritance.

Enter words or phrases, such as `you know`, separated by commas or new lines,
then choose **Apply Words**. Phrases match adjacent timed words from the same
speaker, even across transcription chunks, but not across a pause over half a second.
Phrase matching treats punctuation, symbols and extra spacing as word
separators. `You know,` and `you—know` both match `you know`, but
`you really know` does not. An empty override disables suggestions at that scope.
Invalid Apply keeps the draft, returns focus to the words field, and exposes
the correction guidance on that field. Editing clears the old validation error;
words are not stored until a valid Apply.
Changing words does not rescan or cut audio. The next transcription or explicit
**Find Filler Candidates** uses the new words; a scan refreshes pending suggestions
while retaining reviewed, rejected, adjusted, manual and cut-linked intervals.
Judgments and cuts are never changed by word settings or scans.
Show/speaker edits support Undo and save with the show; app defaults stay on
this Mac. Older shows require the explicit format Update before editing.

Listen using **Word**, **With context**, or **Loop**. Drag boundary handles, use
numeric fields, or make small nudges before deciding. Boundaries cannot cross
unsupported audio or neighboring review intervals in the same lane. Applied
cuts stop expansion on every track. If a new cut spans a red cut line, it
stops at the first line and keeps the audio on the other side.

**Reviewed unchanged**, **Adjusted**, **Not a filler**, and **Needs review**
describe judgments, not accepted cuts. **Revert to detected** restores the
original suggested interval. **Uncertain recognition** flags suspicious repetition
for listening review; it is not an accuracy score.

**Word times are approximate.** Review against audible speech, particularly
consonants and overlapping voices. Raw recognizer text and its original timing
remain separate from your adjusted review.

## Cut time across the spoken tracks

Select a dialogue interval and use the scissors action, or choose **Auto Cut**
on a review row to cut that row's current boundaries. Despite its name, Auto Cut
is a deliberate action on that row, not permission to cut every suggestion.

Turn on **Settings > Editing & Playback > Cut editing > Autoplay after cut**
to hear each edit immediately. Playback starts at the jump-back position
(0.5 seconds before the join by default) and continues until you pause or
reach the end. Leave it off to move the playhead without starting playback.

A synchronized cut removes the shared interval across aligned spoken tracks,
keeping their conversation synchronized. Unpinned supplemental clips follow
their timeline anchors; pinned clips retain their program positions.

When a waveform overview is available, you can pan and zoom through the
edited timeline while finer detail refreshes. The preview follows the new
cut positions. Playback still shows **Preparing playback** if it needs time
to verify or prepare audio.

The **Global cuts** rail shows one cut badge per saved cut. Guides span the
spoken tracks and their gaps; supplemental clip media is not trimmed by these
guides. Speaker mute regions remain local to their speaker's lane.

Use **Show cut** to reveal removed audio for review without restoring it.
The inline toolbar provides action-specific hover help. Its Play action auditions
the edited join while collapsed and the removed audio while expanded;
**Hear cut with context** includes up to half a second on either side.
**Restore** or Undo recovers it. Expanded removed audio is review-only: hide the
cut or choose a production position before placing clips or playing that range
as a mix.

## Mute only one speaker

For a cough, bleed, or unwanted sound that should not shorten the conversation,
select the interval in that speaker's waveform and use its mute action.
A saved speaker mute silences only that speaker's region; no time is removed,
and overlapping speakers stay in place. **Remove mute** or Undo restores it.

This is different from temporary mixer Mute/Solo, which changes listening only.
Neither cuts nor mute regions modify the original recordings. Inspect the result
in [Production Mix](mixer.md) mode before [exporting](export.md).

[User guide](README.md)
