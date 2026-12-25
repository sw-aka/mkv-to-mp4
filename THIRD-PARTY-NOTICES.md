# Third-party notices

The app itself is licensed under the GNU Affero General Public License, version 3 only (see LICENSE).

It comes with two separate programs, `ffmpeg` and `ffprobe`, in `Contents/Helpers`. They are built from these
unmodified projects by `scripts/build-ffmpeg.sh`:

| Project | Version | License | Used for |
|---|---|---|---|
| [FFmpeg](https://ffmpeg.org) | 9.0.3 | GPL, version 3 or later (this build) | Reading, converting and writing video |
| [x264](https://www.videolan.org/developers/x264.html) | commit b35605ac | GPL, version 2 or later | Making H.264 video |
| [dav1d](https://code.videolan.org/videolan/dav1d) | 1.5.5 | BSD 2-Clause | Reading AV1 video |

FFmpeg is mostly licensed under the LGPL. This build turns on its GPL parts and x264, so the two programs as a whole are
under the GPL, version 3 or later. FFmpeg is a trademark of Fabrice Bellard, originator of the FFmpeg project. This app is not
made or endorsed by the FFmpeg project.

The full license texts are in the app: Help > Licenses.

## Source code

Every release on GitHub has a file ending in `-ffmpeg-sources.tar` next to the app. It holds the exact source code of FFmpeg,
x264 and dav1d in that release and the script that builds them.
