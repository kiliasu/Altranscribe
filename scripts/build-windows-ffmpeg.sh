#!/usr/bin/env bash
# Builds the ffmpeg.exe that ships with the Windows app: audio decoding only,
# LGPL, with no DLLs of its own. Needs a mingw-w64 GCC on the PATH.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$PWD/.tools/ffmpeg-windows"
source="ffmpeg-8.1.2"
mkdir -p "$work/build"
cd "$work"
if [[ ! -f "$source.tar.xz" ]]; then
  curl -fL -o "$source.tar.xz" "https://ffmpeg.org/releases/$source.tar.xz"
fi
# The same archive as scripts/setup-android-ffmpeg.ps1.
echo "464beb5e7bf0c311e68b45ae2f04e9cc2af88851abb4082231742a74d97b524c  $source.tar.xz" | shasum -a 256 -c -
[[ -f "$source/configure" ]] || tar -xf "$source.tar.xz"
cd build
"../$source/configure" \
  --target-os=mingw64 --arch=x86_64 --enable-cross-compile \
  --cross-prefix=x86_64-w64-mingw32- --extra-ldflags=-static \
  --disable-autodetect --disable-everything --disable-network \
  --disable-doc --disable-debug --disable-x86asm \
  --disable-ffplay --disable-ffprobe --disable-avdevice --disable-swscale \
  --enable-protocol=file,pipe \
  --enable-demuxer=asf,aac,wav,w64,mp3,mov,matroska,ogg,flac \
  --enable-parser=aac,aac_latm,ac3,dca,flac,mpegaudio,opus,vorbis \
  --enable-decoder='aac*,ac3*,eac3,alac,amr*,dca,flac,mp1*,mp2*,mp3*,opus,speex,truehd,vorbis,wma*,pcm*,adpcm_ms,adpcm_ima_wav,adpcm_ima_qt' \
  --enable-filter=aresample \
  --enable-encoder=pcm_s16le --enable-muxer=pcm_s16le
make -j8 ffmpeg.exe
cp ffmpeg.exe "../$source/COPYING.LGPLv2.1" "$work/"
