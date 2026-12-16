# Export an episode

Choose the toolbar's **Export** button or **File > Export** to deliver the
whole production episode as WAV, MP3, M4A/AAC-LC, or several formats in one job.
This is file export, not podcast hosting or feed publication.

![Whole-episode export options and publication information](../assets/screenshots/export.png)

## Review the production boundaries

The export sheet shows **Episode Start**, **Episode End**, and **Duration**.
It includes saved edits, supplemental Audio Clips, and mixer effects.
It does not export the current selection or append an extra effect tail.

Use the timeline's **Boundaries** menu to set or reset Episode Start/End.
It is also available in the control bar's **More** menu.
Automatic boundaries follow the available production content. If you want
room for an outro or effect decay, review the end explicitly and audition it.

**Speaker In/Out** is a separate pair of boundaries for spoken material.
Setting either marker in **Boundaries** enables **Restrict spoken tracks to
Speaker In/Out** in Mix playback and export. The toolbar's **Boundaries** menu
shows when restriction is on and lets you turn it off. Supplemental music can
continue outside the speaker range. **Edit Boundary Times** labels the
distinction: episode times use Timeline Time; speaker times use original aligned
time. Blank means Automatic.

Select **Production Mix**, then Play to check the result, rather than using
diagnostic source audition. Temporary mixer Solo/Mute is not an export setting.
Resolve source, timing, and effect readiness errors instead of expecting export
to substitute another recording.

## Choose formats

| Format | Available choices |
| --- | --- |
| WAV / PCM | 16-bit, 24-bit, or 32-bit float; 44.1, 48, 88.2, or 96 kHz; mono or stereo; optional TPDF dither for integer output. |
| MP3 | Constant bitrate or variable bitrate quality; 44.1 or 48 kHz; mono or stereo. |
| M4A / AAC-LC | Bitrate; 44.1 or 48 kHz; mono or stereo. |

Choose the combination your destination requires rather than treating a larger
file or sample rate as an automatic quality improvement.

## Optional loudness normalization

**Off (preserve levels)** leaves the mix's level unchanged. Integer WAV, MP3,
and AAC need headroom; overload stops export rather than silently clipping.
Float32 WAV can preserve finite levels above 0 dBFS with normalization off,
but other players may clip them.

Choose **Podcast** for a typical feed. It accounts for mono playback through
two speakers and matches [Buzzsprout's mastering targets](https://www.buzzsprout.com/help/224-magic-mastering-settings).
The other presets use the same integrated target for mono and stereo. They
set levels only, not file format, bit rate, channel layout or upload eligibility.

| Preset | Integrated LUFS | True-peak ceiling | Use |
| --- | ---: | ---: | --- |
| Podcast | -16 stereo / -19 mono | -1 dBTP | General feeds; also within [PRX's podcast range](https://help.prx.org/hc/en-us/articles/360022234293-How-should-I-format-my-podcast-audio-files) |
| Apple Podcasts | -16 | -1 dBTP | [Apple's recommendation](https://podcasters.apple.com/support/893-audio-requirements) is within 1 LU before encoding, with no separate mono target. |
| Spoken word | -18 | -1 dBTP | Speech-led episodes, based on [AES TD1008](https://www.aes.org/community/technical-council/technical-document-aestd1008/). Measures the whole mix, not isolated dialogue. |
| Streaming music | -14 | -1 dBTP | [Spotify music mastering](https://support.spotify.com/us/artists/article/loudness-normalization/), not a [Spotify podcast upload rule](https://support.spotify.com/us/creators/article/publishing-audio-episodes/). |
| Alexa Flash Briefing | -14 | -2 dBTP | [Amazon's short-form Alexa guidance](https://developer.amazon.com/en-US/docs/alexa/flashbriefing/normalizing-the-loudness-of-audio-content.html), not all Amazon podcasts. |
| EBU R 128 broadcast | -23 | -1 dBTP | [European broadcast production](https://tech.ebu.ch/docs/r/r128.pdf). |
| US public radio | -24 | -2 dBTP | [PRX broadcast master](https://help.prx.org/hc/en-us/articles/360003516334-Formatting-Audio-Files-for-Broadcast); MP2 conversion is separate. |

**Custom** lets you enter target LUFS and ceiling dBTP.
Normalization applies fixed gain, not limiting or compression. Peaks or the
+24 dB boost cap can prevent reaching the target. WaveWrangler measures the
decoded delivery and can correct a codec level shift from the original mix,
not from another compressed file. The report shows the final measured level,
gain and whether it reached the target within 0.2 LU.
This differs from per-recording [Auto Input Gain](mixer.md#auto-input-gain).

## Publication information and artwork

Set reusable defaults in **Show Info > Publication** and episode-specific values
in **Episode Info > Publication**. Episode fields can inherit show defaults,
override them, or explicitly omit a value. Private **Notes** are not exported.

Publication information includes public description, creator/artist, publisher,
copyright, genre, language, website, content rating, episode details, and artwork.
Not every field is supported by every output format; review and explicitly
accept the export sheet's listed metadata omissions before exporting.

**Metadata & Artwork (export only)** starts from resolved publication values.
Changes there affect the current export, not the saved show defaults.
You can choose, omit, or inherit artwork.

Publication artwork accepts JPEG/PNG up to 10 MB and 4,096 pixels per side;
embedded export artwork has a stricter 8 MiB limit and is not automatically
shrunk. Choose suitable artwork rather than assuming it will be resized.

## Choose a destination and finish

Set a **Base filename**, select **Choose Folder**, and check the displayed
filenames. Existing files are never replaced: choose a different name or
folder for a subsequent export.

WaveWrangler renders the production mix once into its private local temporary
storage, then creates and verifies every selected format there. Allow local disk
space for the uncompressed mix and encoded files, in addition to destination
space. When possible, WaveWrangler moves each finished file directly into
place, so a sync service sees only the complete file. Across drives it first
tries a temporary folder on the destination drive. If necessary it stages
the copy in the selected folder. It checks every copied byte before publishing.
Rendering uses independent effects in offline mode, larger processing blocks
where supported, and bounded preparation of the next audio window. It is not
paced to playback, but source preparation and effect complexity still affect
completion time; some effects use different processing quality when offline.
If a sync service changes the copy's timestamps, WaveWrangler compares the
copied bytes again. Changed contents or file identity still stop export;
repeated metadata changes can also prevent publication.

Wait for completion and review the result and reported omissions. Lossy formats
may include encoder priming/padding, so their decoded duration is not exact
production timing. If canceling, wait for cleanup before closing; any files
already published remain in the destination. Listen to the delivered files
before distribution.

If destination transfer fails, the error shows a local temporary recovery folder
when verified files could be retained. These are not published deliveries and
temporary storage is not permanent: inspect and reverify them before use.
While the result sheet is open, **Retry Unpublished Files** tries the same
folder without rendering or encoding again. **Retry in Another Folder…**
lets you choose a local folder outside a sync service. Previously published
files stay in their original folder. WaveWrangler rechecks the show, source
access and retained files before publishing. Closing the sheet ends this retry
option. If retry is unavailable, start a new export with only the missing formats.

[User guide](README.md)
