# Soundz

A small macOS app that caps how loud each frequency can get, for everything your Mac plays.

On first launch it plays 8 tones that slowly get louder. Press **Too loud** when one becomes uncomfortable, and that
becomes the maximum for that frequency. You can then drag any point on the chart to adjust it, or click a frequency
label to hear it at its limit.

## My voice

The **My voice** tab changes how your microphone sounds: drag the 8 dots, set the pitch, or start from a preset.
**Record and hear myself** loops a 5-second sample so you can hear each change.

To use the changed voice in Zoom, Discord and so on, turn on **Use in other apps**, click **Add Soundz Mic** (once; it
asks for your password and sound cuts out for a moment), then choose **Soundz Mic** as the microphone in that app.
Soundz has to be running with the switch on, otherwise the mic is silent. The switch is always off at launch.

Soundz Mic is a small audio driver in `Driver/`, installed to `/Library/Audio/Plug-Ins/HAL`. Remove it with
**Remove Soundz Mic** in the menu bar.

## Install

Needs macOS 26 on an Apple silicon Mac.

Download the DMG from [Releases](https://github.com/SkillzNoLogic/soundz/releases/latest) and drag Soundz to Applications.
The app isn't notarized by Apple, so macOS blocks the first launch: open it once, then go to
**System Settings → Privacy & Security** and click **Open Anyway**.

### Build it yourself

Needs Xcode. `./make-dmg.sh` makes the installer.

    ./build.sh
    ditto build/Soundz.app /Applications/Soundz.app
    open /Applications/Soundz.app

macOS asks for permission to record system audio, which is how the app processes sound. Audio is handled in memory on
your Mac: nothing is saved or sent. Quitting the app returns sound to normal.

Don't run it alongside another app that processes all system audio. Soundz pauses itself if Soundly is open.

Tests: `swift test` and `Driver/test.sh` (neither installs anything)

Inspired by the Dynamic Sound feature in [Soundly](https://github.com/blacklemonstudiosdev-cmyk/soundlymac); the code is
written from scratch.
