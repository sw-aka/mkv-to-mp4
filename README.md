# MKV to MP4

A Mac app for films that will not open in QuickTime Player: drop in an MKV, get an MP4. Your MKV is never changed.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/ready-dark.png">
  <img alt="The app with a film chosen. It says that the picture is copied, which sound and subtitles are included, and where the MP4 will be saved." src="docs/screenshots/ready-light.png">
</picture>

It copies the picture where it can, which is about as fast as copying the file and loses no quality. Where it cannot, it converts the
picture, which takes longer. It tells you which before you start.

## Download and install

1. Download the ZIP file from the [latest release](https://github.com/sw-aka/mkv-to-mp4/releases/latest) and open it.
2. Drag **MKV to MP4** into your Applications folder.
3. Open it. macOS says **“MKV to MP4” Not Opened**, because the app is not notarized by Apple. Click **Done**, not **Move to Trash**.
4. Open **System Settings > Privacy & Security**, scroll down to the message about MKV to MP4, click **Open Anyway**.
   Click **Open Anyway** again and enter an administrator password.
   On macOS 14 or older, you can instead hold Control, click the app, choose **Open** and then **Open** again.

macOS may ask for steps 3 and 4 again after an update. Nothing else needs to be installed: the video tools are inside the app.

**Requirements:** macOS 12 or newer, on a Mac with Apple silicon or an Intel processor. Tested on macOS 27.

## Convert a film

Drop one or more MKV films on the window, or click **Choose Films…**. For each film the app says what will be copied, converted or left
out. Then click **Convert to MP4**. The MP4 is saved next to the original unless you choose another place. Several films are converted one
after the other, and the Mac stays awake until they are done.

![A film is dropped into the app, converted and shown as finished.](docs/screenshots/convert.gif)

| Result | What it does |
|---|---|
| **Keep the quality** | Copies H.264, HEVC, AV1 and MPEG-4 video, and AAC, MP3, ALAC, AC-3 and E-AC-3 audio. Converts anything else to H.264 or AAC, also the MPEG-4 of DivX and Xvid films, which QuickTime Player cannot show. |
| **Play almost anywhere** | Converts everything to H.264 and AAC. Slower, with a small loss of quality. |
| **Exact copy** | Copies video and audio as they are. Says so if MP4 cannot hold them. |

A copied picture keeps its format, so an older Mac or TV may not show it. If that happens, use **Play almost anywhere**.

**What is kept:** the film, all audio tracks, all text subtitles, their names and languages, chapters, and common details such
as the title. Cover pictures, attached fonts and extra video tracks are left out. Surround sound that has to be converted
becomes 5.1. HDR films converted to H.264 can look paler; **Keep the quality** copies them instead when it can. Films with Dolby
Vision colours only are copied, never converted.

**Subtitles:** text subtitles (SRT, ASS, SSA, WebVTT) become standard MP4 subtitles, without colours, special fonts or
positions. Lines shown at the same time are joined, up to eight at once. PGS subtitles, common on Blu-ray films, are
pictures. The app reads them as text with macOS text recognition, which can make mistakes; you can turn this off. Tracks in a language macOS
cannot read are left out. The app tells you when it has to leave out other picture subtitles, such as VobSub.

## Your files are safe

- The original is only read, never changed.
- An existing file is replaced only if you agree to it in the save dialog.
- If you cancel, the disk fills up or a conversion fails, the unfinished MP4 is removed.
- If the original is damaged, the app warns you to check the MP4.

## Privacy

Videos never leave your Mac. The app does not use the internet, and its video tools are built without any network code.
**Look for a New Version…** and **Source Code…** open the project's website in your browser.

## Update and uninstall

To update, choose **MKV to MP4 > Look for a New Version…**, download the new ZIP and replace the app in your Applications
folder. To uninstall, drag the app to the Trash.

## Verify your download (optional)

Safari normally unpacks the ZIP and does not keep it. To keep it, first turn off **Safari > Settings > General > Open “safe” files
after downloading**. Then download the ZIP and its `.sha256` file from the release page, and run this in Terminal before you open the ZIP:

```sh
cd ~/Downloads && shasum -a 256 -c MKV-to-MP4-*.zip.sha256
```

It must say `OK`.

## Build it yourself

With Xcode or its command line tools installed:

```sh
git clone https://github.com/sw-aka/mkv-to-mp4.git
cd mkv-to-mp4
./build.sh
```

The app appears in `dist/`. The first build also compiles the video tools and takes several minutes.

## License

MKV to MP4 is free software under the GNU Affero General Public License, version 3 only (`AGPL-3.0-only`), without any warranty: see
[LICENSE](LICENSE). It includes FFmpeg (GPL version 3), x264 and dav1d, which keep their own licenses: see [third-party notices](THIRD-PARTY-NOTICES.md). Their source code is attached to every release.
