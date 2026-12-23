# Soundz

A small macOS app that caps how loud each frequency can get, for everything your Mac plays.

On first launch it plays 8 tones that slowly get louder. Press **Too loud** when one becomes uncomfortable, and that
becomes the maximum for that frequency. You can then drag any point on the chart to adjust it, or click a frequency
label to hear it at its limit.

Needs macOS 26 and Xcode.

    ./build.sh
    ditto build/Soundz.app /Applications/Soundz.app
    open /Applications/Soundz.app

macOS asks for permission to record system audio, which is how the app processes sound. Audio is handled in memory on
your Mac: nothing is saved or sent. Quitting the app returns sound to normal.

Don't run it alongside another app that processes all system audio. Soundz pauses itself if Soundly is open.

Tests: `swift test`

Inspired by the Dynamic Sound feature in [Soundly](https://github.com/blacklemonstudiosdev-cmyk/soundlymac); the code is
written from scratch.
