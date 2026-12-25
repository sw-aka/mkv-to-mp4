#!/bin/bash
# Build the small, universal ffmpeg and ffprobe that ship inside the app.
#
# Everything comes from pinned source with a checked hash: FFmpeg, x264 (H.264
# encoder), dav1d (AV1 decoder), and the build tools nasm, meson and ninja.
# Nothing is installed on the Mac. The result lands in .build/ffmpeg:
#   bin/       ffmpeg and ffprobe for Apple silicon and Intel
#   licenses/  the licence texts that go into the app
#
# The build leaves out everything the app does not use. In particular there is
# no network code and the only container readers are Matroska, MP4 and SRT, so a
# hostile video cannot make FFmpeg open a URL or another file.
set -euo pipefail

# "--sources FOLDER" only downloads and checks the sources and puts them in FOLDER. It runs none of them.
SOURCES_ONLY=""
if [ "${1:-}" = --sources ]; then SOURCES_ONLY="${2:?Usage: build-ffmpeg.sh [--sources FOLDER]}"; fi

FFMPEG_VERSION=9.0.3
FFMPEG_SHA256=ca9648b3add91f598ae8fecdddc18d8e58adc210efff22fd14a3ed39664aa7da
X264_COMMIT=b35605ace3ddf7c1a5d67a2eb553f034aef41d55
DAV1D_VERSION=1.5.5
DAV1D_SHA256=ca96b1d0ba3f01f55de7231d775892b64994ba061aaeeaaa4f662a390b3abf9e
NASM_VERSION=3.02
NASM_SHA256=87336eba53b4acfe917424ab5d500d2b0054d9f5148d35c2273ccf2cfb712f0d
MESON_WHEEL=meson-1.9.1-py3-none-any.whl
MESON_SHA256=f824ab770c041a202f532f69e114c971918ed2daff7ea56583d80642564598d0
NINJA_WHEEL=ninja-1.13.2-py3-none-macosx_10_9_universal2.whl
NINJA_SHA256=fd82e26c0706ad4ab88e5fdd26f3fab0a987a90f810160f6c322e752c6af298b
export MACOSX_DEPLOYMENT_TARGET=12.0

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/.build/ffmpeg"
WORK="$OUT/work"
JOBS="${BUILD_JOBS:-4}"
ID="$(shasum -a 256 "$0" | cut -d' ' -f1)"

if [ -z "$SOURCES_ONLY" ] && [ "$(cat "$OUT/build-id" 2>/dev/null || true)" = "$ID" ]; then
  echo "FFmpeg $FFMPEG_VERSION is already built."
  exit 0
fi

rm -rf "$WORK"
mkdir -p "$OUT/downloads" "$WORK"

fetch() { # name url sha256
  local file="$OUT/downloads/$1"
  if [ ! -f "$file" ]; then
    curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 --retry 3 --max-time 300 "$2" -o "$file.part"
    mv "$file.part" "$file"
  fi
  if ! printf '%s  %s\n' "$3" "$file" | shasum -a 256 -c - >/dev/null; then
    echo "Checksum mismatch: $file" >&2
    rm -f "$file"
    exit 1
  fi
}

run() { # log command...
  local log="$OUT/$1.log"
  shift
  "$@" >"$log" 2>&1 || { tail -40 "$log" >&2; echo "Failed; full log: $log" >&2; exit 1; }
}

# x264 has no release archives. The commit ID pins the content.
fetch_x264() {
  local X264_GIT="$OUT/downloads/x264.git"
  if ! git -C "$X264_GIT" cat-file -e "$X264_COMMIT^{commit}" 2>/dev/null; then
    rm -rf "$X264_GIT"
    git init -q --bare "$X264_GIT"
    git -C "$X264_GIT" fetch -q --depth 1 https://code.videolan.org/videolan/x264.git "$X264_COMMIT"
  fi
  git -C "$X264_GIT" archive --prefix="x264-$X264_COMMIT/" --format=tar "$X264_COMMIT" >"$WORK/x264.tar"
}

echo "Fetching sources..."
fetch "ffmpeg-$FFMPEG_VERSION.tar.xz" "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz" "$FFMPEG_SHA256"
fetch "dav1d-$DAV1D_VERSION.tar.xz" "https://downloads.videolan.org/pub/videolan/dav1d/$DAV1D_VERSION/dav1d-$DAV1D_VERSION.tar.xz" "$DAV1D_SHA256"
if [ -n "$SOURCES_ONLY" ]; then
  fetch_x264
  mkdir -p "$SOURCES_ONLY"
  cp "$OUT/downloads/ffmpeg-$FFMPEG_VERSION.tar.xz" "$OUT/downloads/dav1d-$DAV1D_VERSION.tar.xz" "$0" "$SOURCES_ONLY/"
  gzip -n -9 <"$WORK/x264.tar" >"$SOURCES_ONLY/x264-$X264_COMMIT.tar.gz"
  rm -rf "$WORK"
  exit 0
fi

rm -rf "$OUT/bin" "$OUT/licenses" "$OUT/build-id"
mkdir -p "$OUT/bin" "$OUT/licenses"
fetch "nasm-$NASM_VERSION.tar.xz" "https://www.nasm.us/pub/nasm/releasebuilds/$NASM_VERSION/nasm-$NASM_VERSION.tar.xz" "$NASM_SHA256"
fetch "$MESON_WHEEL" "https://files.pythonhosted.org/packages/py3/m/meson/$MESON_WHEEL" "$MESON_SHA256"
fetch "$NINJA_WHEEL" "https://files.pythonhosted.org/packages/py3/n/ninja/$NINJA_WHEEL" "$NINJA_SHA256"

fetch_x264

echo "Preparing build tools..."
tar -xf "$OUT/downloads/nasm-$NASM_VERSION.tar.xz" -C "$WORK"
mkdir -p "$WORK/tools/bin"
(cd "$WORK/nasm-$NASM_VERSION" && run nasm-configure ./configure --prefix="$WORK/tools" && run nasm-make make -j"$JOBS" nasm)
cp "$WORK/nasm-$NASM_VERSION/nasm" "$WORK/tools/bin/"
unzip -q "$OUT/downloads/$MESON_WHEEL" -d "$WORK/tools/meson"
unzip -q "$OUT/downloads/$NINJA_WHEEL" -d "$WORK/tools/ninja"
NINJA_BIN="$(find "$WORK/tools/ninja" -type f -name ninja | head -1)"
cp "$NINJA_BIN" "$WORK/tools/bin/ninja"
chmod +x "$WORK/tools/bin/ninja"
export PATH="$WORK/tools/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PYTHONPATH="$WORK/tools/meson" PYTHONDONTWRITEBYTECODE=1
# Keep the version scripts of these projects from describing this repository.
export GIT_CEILING_DIRECTORIES="$WORK"
meson() { python3 -m mesonbuild.mesonmain "$@"; }

DECODERS=h264,hevc,vvc,libdav1d,vp8,vp9,mpeg1video,mpeg2video,mpeg4,msmpeg4v1,msmpeg4v2,msmpeg4v3
DECODERS+=,h263,flv,wmv1,wmv2,wmv3,vc1,theora,prores,mjpeg,ffv1,huffyuv,ffvhuff,utvideo,rawvideo,dvvideo
DECODERS+=,rv10,rv20,rv30,rv40,vp6,vp6f,cinepak
DECODERS+=,aac,aac_latm,ac3,eac3,dca,truehd,mlp,mp1,mp2,mp3,flac,alac,vorbis,opus,wavpack,tta
DECODERS+=,wmav1,wmav2,wmapro,wmalossless,cook,adpcm_ms,adpcm_ima_wav,pcm_*
DECODERS+=,subrip,srt,ass,ssa,webvtt,movtext,text,pgssub

for ARCH in arm64 x86_64; do
  echo "Building for $ARCH..."
  BUILD="$WORK/$ARCH"
  PREFIX="$BUILD/prefix"
  mkdir -p "$BUILD"
  case "$ARCH" in
    arm64) HOST=aarch64-apple-darwin; CPU=aarch64 ;;
    x86_64) HOST=x86_64-apple-darwin; CPU=x86_64 ;;
  esac

  tar -xf "$WORK/x264.tar" -C "$BUILD"
  (
    cd "$BUILD/x264-$X264_COMMIT"
    if [ "$ARCH" = x86_64 ]; then export AS=nasm; else export AS="$PWD/tools/gas-preprocessor.pl -arch aarch64 -- clang -arch arm64"; fi
    CC="clang -arch $ARCH" run "x264-configure-$ARCH" ./configure --host="$HOST" --prefix="$PREFIX" \
      --enable-static --enable-pic --disable-cli --disable-opencl
    run "x264-make-$ARCH" make -j"$JOBS" install-lib-static
  )

  tar -xf "$OUT/downloads/dav1d-$DAV1D_VERSION.tar.xz" -C "$BUILD"
  cat >"$BUILD/cross.txt" <<EOF
[binaries]
c = ['clang', '-arch', '$ARCH']
ar = 'ar'
strip = 'strip'
nasm = 'nasm'
[host_machine]
system = 'darwin'
cpu_family = '$CPU'
cpu = '$CPU'
endian = 'little'
EOF
  run "dav1d-configure-$ARCH" meson setup "$BUILD/dav1d" "$BUILD/dav1d-$DAV1D_VERSION" --cross-file "$BUILD/cross.txt" \
    --prefix="$PREFIX" --libdir=lib --buildtype=release --default-library=static -Denable_tools=false -Denable_tests=false
  run "dav1d-make-$ARCH" ninja -j "$JOBS" -C "$BUILD/dav1d" install

  # pkg-config is not part of macOS, so answer FFmpeg's two questions directly.
  cat >"$BUILD/pkg-config" <<EOF
#!/bin/sh
case " \$* " in *" --version "*) echo 0.29; exit 0 ;; esac
case " \$* " in *x264*|*dav1d*) ;; *) exit 1 ;; esac
case " \$* " in
  *" --exists "*) exit 0 ;;
  *" --cflags "*) echo "-I$PREFIX/include" ;;
  *" --libs "*) case " \$* " in *x264*) echo "-L$PREFIX/lib -lx264" ;; *) echo "-L$PREFIX/lib -ldav1d" ;; esac ;;
  *) echo ;;
esac
EOF
  chmod +x "$BUILD/pkg-config"

  tar -xf "$OUT/downloads/ffmpeg-$FFMPEG_VERSION.tar.xz" -C "$BUILD"
  (
    cd "$BUILD/ffmpeg-$FFMPEG_VERSION"
    run "ffmpeg-configure-$ARCH" ./configure \
      --prefix=/usr/local --arch="$CPU" --target-os=darwin --enable-cross-compile \
      --cc="clang -arch $ARCH" --pkg-config="$BUILD/pkg-config" \
      --extra-cflags='-fstack-protector-strong' \
      --enable-gpl --enable-version3 --enable-static --disable-shared --enable-pic \
      --disable-autodetect --disable-everything --disable-network --disable-doc --disable-debug \
      --disable-ffplay --disable-avdevice --enable-zlib --enable-bzlib \
      --enable-libx264 --enable-libdav1d \
      --enable-protocol=file,pipe --enable-demuxer=matroska,mov,srt --enable-muxer=mp4,sup,srt \
      --enable-decoder="$DECODERS" --enable-encoder=libx264,aac,movtext,subrip \
      --enable-parsers --enable-bsfs \
      --enable-filter=null,anull,copy,acopy,format,aformat,scale,aresample,trim,atrim,setpts,asetpts,bwdif
    run "ffmpeg-make-$ARCH" make -j"$JOBS" ffmpeg ffprobe
  )
done

for TOOL in ffmpeg ffprobe; do
  lipo -create "$WORK/arm64/ffmpeg-$FFMPEG_VERSION/$TOOL" "$WORK/x86_64/ffmpeg-$FFMPEG_VERSION/$TOOL" -output "$OUT/bin/$TOOL"
  # A program that needs a library from outside macOS would not start elsewhere.
  if otool -L "$OUT/bin/$TOOL" | grep -v '^/\|:$' | grep -Ev '^\s+(/usr/lib/|/System/Library/)'; then
    echo "$TOOL depends on a library that is not part of macOS." >&2
    exit 1
  fi
done
"$OUT/bin/ffmpeg" -hide_banner -protocols >"$OUT/protocols.txt" 2>&1
if grep -Eq 'http|tcp|udp|concat|crypto|data|ftp|tls' "$OUT/protocols.txt"; then
  echo "The FFmpeg build contains a protocol it should not have." >&2
  exit 1
fi

cp "$WORK/arm64/ffmpeg-$FFMPEG_VERSION/COPYING.GPLv3" "$OUT/licenses/FFmpeg-GPL-3.0.txt"
cp "$WORK/arm64/ffmpeg-$FFMPEG_VERSION/LICENSE.md" "$OUT/licenses/FFmpeg-LICENSE.md"
cp "$WORK/arm64/x264-$X264_COMMIT/COPYING" "$OUT/licenses/x264-GPL-2.0.txt"
cp "$WORK/arm64/dav1d-$DAV1D_VERSION/COPYING" "$OUT/licenses/dav1d-BSD-2-Clause.txt"
rm -rf "$WORK"
echo "$ID" >"$OUT/build-id"
ls -l "$OUT/bin"
