# RallyCut

<img src="packaging/AppIcon-1024.png" width="128" alt="RallyCut icon">

A free Mac app that finds every rally in a volleyball match video and cuts out the dead time.

Everything runs on your Mac. Your video is never uploaded or modified. The app goes online only to check GitHub for a new version, and you can turn that off in the RallyCut menu.

## Install

You need a Mac with Apple silicon (M1 or later) and macOS 14 or later.

1. Download the DMG from the [latest release](../../releases/latest) and drag RallyCut to Applications.
2. Open it. macOS blocks it the first time, because the app is not registered with Apple. Click Done.
3. Go to System Settings > Privacy & Security, scroll down, and click Open Anyway.

## What it does

- **Cuts dead time.** Drop in a match video. The app finds the rallies from the ball and the referee's whistle, at about 3 seconds per minute of video on an M2.
- **Exports** all rallies as one video, only the starred ones, or one clip per rally.
- **Picks highlights** that fit in 1 to 10 minutes.
- **Lists touches** (serve, pass, set, attack, block, dig) and lets you filter, fix and export them.
- **Makes player reels** for players on the near court, with help from jersey numbers.

## What to expect

It works best on indoor, refereed matches filmed from behind the end line with the camera left in place. Rallies are found reliably in that setting. Touch names, player picks and the estimated score are guesses that need a check: on the author's own test videos the app finds about 4 in 5 touches and names about 3 in 4 of those correctly. Help > Recording Tips explains how to film for better results.

## Build

With Xcode installed:

    ./build.sh       # makes RallyCut.app
    ./make_dmg.sh    # makes the installer in dist/

A fork should set its own `REPO` and `UPDATE_KEY` in `packaging/release.conf`, or leave `REPO` empty to turn updates off. The key pair is made with Sparkle's `generate_keys --account rallycut` (after a build, the tool is under `.build/artifacts`); the account name must be the `UPDATE_ACCOUNT` in that file. `UPDATE_KEY` is the public key it prints.

## License

RallyCut is under the [MIT License](LICENSE). It includes:

- VballNet ball tracking model by Alexander Sigatchov, MIT (`models/RAVEL-LICENSE`)
- RF-DETR Medium player detector by Roboflow, Apache 2.0, converted to Core ML (`packaging/RF-DETR-LICENSE.txt`)
- Sparkle updater, MIT and others (`packaging/Sparkle-LICENSE.txt`)
