# Node only builds the web tools: react turns them into static HTML and JS,
# which nginx in the release image serves. That output does not depend on the
# CPU, so this stage runs on the BUILD platform and one copy of it goes into
# every target image (checked 2026-10-25: all 55 files under /www/webtools are
# byte-identical between the published amd64 and arm64 v1.3.8 images). Built
# per target instead, a cross-build ran yarn under QEMU for the arm64 leg,
# which took about 17 minutes and once died there with SIGILL, leaving the
# build hung until the CI job timed out six hours later.
FROM --platform=$BUILDPLATFORM node:24-alpine3.25 AS webtools
# set working directory
# this is the working folder in the container
# from which the app will be running from
WORKDIR /app
# copy everything to /app directory
# as opposed to on dev, in prod everything is copied to docker
COPY ./webtools/ /app
# add the node_modules folder to $PATH
ENV PATH /app/node_modules/.bin:$PATH

# install and cache dependencies
# yarn 1.x defaults --network-timeout to 30 s, which is a ceiling on each
# request INCLUDING the CPU time yarn spends alongside it. On a slower build
# host that expires mid-install and yarn reports it as "There appears to be
# trouble with your network connection", which reads like a network fault and
# is not one. Measured on a Raspberry Pi 4 (arm64, native, not emulated): this
# install needs 145 s and yarn stays CPU-bound at 100-148 % the whole time,
# while the package it died on fetches in 0.23 s from inside this same image.
# The raised ceiling costs nothing on a fast host, where the install finishes
# long before any timeout is in reach.
RUN yarn --network-timeout 600000
#build the project for production
RUN yarn build

##############################
# Build the NGINX-build image.
FROM alpine:3.25
ARG NGINX_VERSION=1.30.9
ARG NGINX_SHA256=ac9d2bdee6da1f98e12eedf25775048dab2ca2253a4979f54f0402eaaf414039
ARG NGINX_RTMP_VERSION=1.2.2
ARG NGINX_RTMP_SHA256=07f19b7bffec5e357bb8820c63e5281debd45f5a2e6d46b1636d9202c3e09d78

# 16-channel AAC needs a PCE configuration in libavcodec/aacenc.c's
# aac_pce_configs[]. Releases 7.0 to 8.1 carry one for the HEXADECAGONAL
# layout; 9.0 removed it (commit c92c6cbf19), so on 9.0 a 16-channel AAC encode
# fails at encoder init with "Unsupported channel layout", at run time, from an
# image that builds clean. 9.1 is the first release with ambisonic PCE
# configurations for 4, 9 and 16 channels (FFmpeg#24218): a 16-channel encode
# works only when the input is tagged "ambisonic 3", and hexadecagonal is
# refused. Decoding is unaffected: 9.1 reads the hexadecagonal PCE that OBS
# Music Edition and older encoders send, channel order intact (measured
# 2026-12-12, in this image on arm64 and amd64). So the scripts that ENCODE
# 16-channel AAC inside this image retag first (channelmap ... channel_layout
# ambisonic 3), and never use -ac 16, which means the 9.1.6 layout (with an
# LFE) on 9.1. Do not move to a release without re-checking both directions.
# Version numbers here are release names, matching FFMPEG_VERSION and the
# ffmpeg.org tarball; the corresponding git tags carry an "n" prefix (n9.1).
ARG FFMPEG_VERSION=9.1
ARG FFMPEG_SHA256=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433

ARG PREFIX=/opt/ffmpeg
ARG LD_LIBRARY_PATH=/opt/ffmpeg/lib
ARG MAKEFLAGS="-j4"


# Build dependencies.
RUN apk add --update \
  build-base \
  coreutils \
  freetype-dev \
  gcc \
  lame-dev \
  libogg-dev \
  libass \
  libass-dev \
  libvpx-dev \
  libvorbis-dev \
  libwebp-dev \
  libtheora-dev \
  opus-dev \
  openssl \
  openssl-dev \
  patch \
  pkgconf \
  pkgconfig \
  rtmpdump-dev \
  wget \
  xz \
  x264-dev \
  x265-dev \
  nasm \
  ca-certificates \
  curl \
  libc-dev \
  libgcc \
  linux-headers \
  make \
  musl-dev \
  pcre2 \
  pcre2-dev \
  zlib-dev \
  inotify-tools \
  certbot

# Get FFmpeg source from the ffmpeg.org release tarball and verify it against a
# pinned SHA-256. The release .tar.xz is a signed, immutable artifact; GitHub's
# /archive/refs/tags/ tarballs are generated on demand and their bytes (hence
# hash) have changed before, so a pin is only meaningful against the release
# tarball, not the archive URL. This hash is the one FFmpeg's release signing
# key (FCF9 86EA 15E6 E293 A564 4F10 B432 2F04 D676 58D8) signs for 9.1; a
# mismatch aborts the build rather than compiling unexpected source.
#
# ffmpeg.org drops the odd connection: on 2026-10-26 one of two parallel CI
# builds failed with "Unable to establish SSL connection", and an hour later a
# connection from elsewhere timed out once and then worked. wget treats an SSL
# failure as final whatever --tries says, so this is curl, which retries every
# kind of failure. The hash check below still decides what gets built.
RUN cd /tmp/ && \
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 15 --connect-timeout 60 \
    -o ffmpeg-${FFMPEG_VERSION}.tar.xz https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz && \
  echo "${FFMPEG_SHA256}  ffmpeg-${FFMPEG_VERSION}.tar.xz" | sha256sum -c - && \
  xz -dc ffmpeg-${FFMPEG_VERSION}.tar.xz | tar -xf - && rm ffmpeg-${FFMPEG_VERSION}.tar.xz

# Fixes not yet in an FFmpeg release, applied in order with
# no fuzz (GNU patch -F0, so a patch that no longer fits stops the build). Each
# patch file names its upstream pull request; delete it when a release carries
# it. 01: no bitstreamSwitching attribute (PR 27036). 02: the
# codecs value "Opus", the ISO BMFF sample entry, in fMP4 manifests (PR 27032;
# FFmpeg master fixes the same fault with PR 27030). 03: join, which puts the
# four audio tracks together, ends when they end unevenly (FFmpeg PR 27406).
# 04: maxSegmentDuration covers the longest segment, and the manifest's
# durations keep every digit (PR 27133). 05: the first picture of an open-GOP
# segment (mostly HEVC) keeps its own timestamp (after PR 24884). 06:
# startWithSAP is measured from the video (PR 27123).
# 07: AudioChannelConfiguration holds the code of a loudspeaker layout and is
# left out for ambisonics (PR 26892, with a correction of our own).
COPY patches/ffmpeg/ /tmp/ffmpeg-patches/
RUN for p in /tmp/ffmpeg-patches/*.patch; do [ -e "$p" ] || continue; patch -d /tmp/ffmpeg-${FFMPEG_VERSION} -p1 -F0 < "$p" || exit 1; done

# --enable-nonfree gates GPL-incompatible libraries (e.g. libfdk_aac); this
# build links none of them, so the flag is a no-op that only marks the binary
# non-redistributable. Default on (behaviour unchanged); build with
# --build-arg ENABLE_NONFREE=0 for a redistributable image.
ARG ENABLE_NONFREE=1
# --disable-autodetect: configure otherwise links every library it happens to
# find in the build stage (on Alpine 3.25 that pulled in libxcb and libbz2,
# which the release stage does not install, and ffmpeg failed to start). The
# libraries are named instead: zlib, x264, libopus, libvpx (configure still
# enables musl's iconv, which needs no package).
# Compile ffmpeg.
RUN cd /tmp/ffmpeg-${FFMPEG_VERSION} && \
   ./configure \
   --enable-version3 \
   --enable-gpl \
   $( [ "${ENABLE_NONFREE}" = "1" ] && printf '%s' '--enable-nonfree' ) \
   --enable-small \
   --disable-autodetect \
   --enable-zlib \
   --enable-libx264 \
   --enable-libopus \
   --enable-libvpx \
   --disable-debug \
   --disable-doc \
   --disable-ffplay \
   --extra-cflags="-I${PREFIX}/include" \
   --extra-ldflags="-L${PREFIX}/lib" \
   --extra-libs="-lpthread -lm" \
   --prefix="${PREFIX}" && \
    make && make install && make distclean

#COPY /tmp/ffmpeg-${FFMPEG_VERSION}/build/ffmpeg /usr/local/bin/

# nginx and the RTMP module are pinned by SHA-256 like FFmpeg, and fetched with
# curl for the same retry reason. nginx 1.30.9 is the stable release; its
# tarball is signed by nginx.org (Roman Arutyunyan, 4338 7825 DDB1 BB97 EC36
# BA5D 007C 8D7C 15D8 7369), the signature checked against the key from
# nginx.org/keys when the pin was taken. The RTMP module has no signed release,
# so its pin is the v1.2.2 archive, whose SHA-512 is the one Alpine 3.25's own
# nginx package builds the module from. GitHub generates archive tarballs on
# demand (see the FFmpeg comment above): if this hash ever stops matching while
# the tag is unchanged, clone the tag and check the commit instead of loosening
# the pin. Both build with no compiler warning under Alpine 3.25's gcc 15
# (measured 2026-12-12), so nginx's own -Werror stays in force.
# Get nginx source.
RUN cd /tmp && \
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 15 -o nginx-${NGINX_VERSION}.tar.gz https://nginx.org/download/nginx-${NGINX_VERSION}.tar.gz && \
  echo "${NGINX_SHA256}  nginx-${NGINX_VERSION}.tar.gz" | sha256sum -c - && \
  tar zxf nginx-${NGINX_VERSION}.tar.gz && \
  rm nginx-${NGINX_VERSION}.tar.gz

# Get nginx-rtmp module, and keep the stream's frame rate as a double: v1.2.2
# stores it as an integer, so 29.97 fps reached the transcoder as 29 and the
# manifest said frameRate="29/1". The patch file says where the change comes
# from (upstream pull request 463, never merged).
COPY patches/nginx-rtmp-frame-rate.patch /tmp/
RUN cd /tmp && \
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 15 -o v${NGINX_RTMP_VERSION}.tar.gz https://github.com/arut/nginx-rtmp-module/archive/v${NGINX_RTMP_VERSION}.tar.gz && \
  echo "${NGINX_RTMP_SHA256}  v${NGINX_RTMP_VERSION}.tar.gz" | sha256sum -c - && \
  tar zxf v${NGINX_RTMP_VERSION}.tar.gz && rm v${NGINX_RTMP_VERSION}.tar.gz && \
  patch -d nginx-rtmp-module-${NGINX_RTMP_VERSION} -p1 < nginx-rtmp-frame-rate.patch

# Compile nginx with nginx-rtmp module. Not --with-debug: in a debug build
# nginx-rtmp's exec writes every command line it starts, the publish name
# included, to the command's stderr, which here is /tmp/nginx_rtmp_ffmpeg_log,
# and a publish name can be a stream key.
RUN cd /tmp/nginx-${NGINX_VERSION} && \
  ./configure \
  --prefix=/usr/local/nginx \
  --add-module=/tmp/nginx-rtmp-module-${NGINX_RTMP_VERSION} \
  --conf-path=/etc/nginx/nginx.conf \
  --with-threads \
  --with-file-aio \
  --with-http_ssl_module \
  --with-cc-opt="-Wimplicit-fallthrough=0" && \
  cd /tmp/nginx-${NGINX_VERSION} && make && make install

##############################
# GPAC's dasher writes the live manifest when PACKAGER=gpac (dash-package.sh
# says why). It is built from source, not taken from Alpine's package, because
# the multi-Period live use needs fixes that no GPAC release carries yet. The
# build takes a pinned commit of GPAC's master and applies patches/gpac/ in
# order; each patch file names the upstream pull request it comes from, or
# says it has not been submitted yet, and is deleted when GPAC merges it and
# GPAC_COMMIT moves past it.
#
# One static gpac binary with zlib and only the parts the packager uses: the
# dasher, the MP4 reader and writer, and the file and pipe I/O. GPAC can also
# read AVI, Ogg, WAV, subtitles and much else that never reaches it here, and a
# fault in code that is not in the binary needs no fix (the ten vulnerabilities
# published for GPAC in January 2026 are all in parts left out). crypto is in
# because without it the dasher refuses every stream, encrypted or not.
# configure ignores a feature name it does not know and only prints a note, so
# the build looks for that note.
FROM alpine:3.25 AS gpac
ARG GPAC_COMMIT=372ac036e368ccea7ec6618f0e56475e40726f6e
ARG GPAC_SHA256=d34cdbce2944938714998988abb4ee0f1f6a55763a99f28172000f65e11735d1
RUN apk add --no-cache build-base curl linux-headers patch pkgconf zlib-dev zlib-static
COPY patches/gpac/ /tmp/gpac-patches/
RUN cd /tmp && \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 15 -o gpac.tar.gz https://github.com/gpac/gpac/archive/${GPAC_COMMIT}.tar.gz && \
    echo "${GPAC_SHA256}  gpac.tar.gz" | sha256sum -c - && \
    mkdir gpac && tar -xzf gpac.tar.gz --strip-components=1 -C gpac && rm gpac.tar.gz && \
    for p in /tmp/gpac-patches/*.patch; do [ -e "$p" ] || continue; patch -d gpac -p1 -F0 < "$p" || exit 1; done && \
    cd gpac && \
    ./configure --prefix=/opt/gpac --static-bin --use-zlib=system \
      --disable-all --disable-dvb4linux \
      --enable-log --enable-threads --enable-doc --enable-crypto --enable-parsers \
      --enable-isoff --enable-isoff-write --enable-isoff-frag \
      --enable-fin --enable-pin --enable-fout \
      --enable-mp4dmx --enable-mp4mx --enable-dasher > configure.log && \
    cat configure.log && ! grep -i unknown configure.log && \
    make -j4 && install -D -m 755 bin/gcc/gpac /opt/gpac/bin/gpac && \
    /opt/gpac/bin/gpac -p=0 -h dasher >/dev/null

##########################
# Build the release image.
FROM alpine:3.25
LABEL MAINTAINER Alfred Gutierrez <alf.g.jr@gmail.com>

# Set default ports.
ENV HTTP_PORT 80
ENV HTTPS_PORT 443
ENV RTMP_PORT 1935

# apk add installs what is missing but never upgrades what the base image
# already carries (busybox, musl, ssl_client among them), so a fix Alpine
# publishes for those reaches the image only through the upgrade.
# su-exec is for ambisonic-box's loop-source, which reuses this image: it starts
# as root only to step down to the owner of its content directory before it
# runs anything, the pattern of the official Alpine images.
RUN apk upgrade --update && apk add \
  ca-certificates \
  gettext \
  openssl \
  pcre2 \
  lame \
  libogg \
  curl \
  libass \
  libvpx \
  libvorbis \
  libwebp \
  libtheora \
  opus \
  rtmpdump \
  x264-dev \
  x265-dev \
  inotify-tools \
  certbot \
  sudo \
  socat \
  su-exec

COPY --from=1 /opt/ffmpeg/bin/ffmpeg /usr/local/bin
COPY --from=1 /usr/local/nginx /usr/local/nginx
COPY --from=1 /etc/nginx /etc/nginx
COPY --from=gpac /opt/gpac/bin/gpac /usr/local/bin/gpac

# Add NGINX path, config and static files.
ENV PATH "${PATH}:/usr/local/nginx/sbin"
ADD nginx-transcoder/nginx.conf /etc/nginx/nginx.conf.template
ADD nginx-transcoder/nginx-no-ssl.conf /etc/nginx/nginx-no-ssl.conf.template
ADD nginx-transcoder/static /www/static

# Cleanup.
RUN rm -rf /var/cache/* /tmp/*

COPY --from=webtools /app/build /www/webtools

EXPOSE 1935
EXPOSE 8000

# Add the nginx user since we don't want to run as root. The uid stays 82, as
# before. The group is a system group with whatever id addgroup picks: Alpine
# 3.25's base layout already has gid 82 (www-data), and nothing here depends on
# the group id (the DASH tree is world-writable, the transcoder log 666).
RUN set -x ; \
    addgroup -S nginx && \
    adduser -u 82 -D -h /home/nginx -s /bin/sh -G nginx nginx

COPY nginx-transcoder/entrypoint.sh nginx-letsencrypt
COPY nginx-transcoder/certbot.sh certbot.sh
COPY nginx-transcoder/direct-dash-gate.sh /usr/local/bin/direct-dash-gate.sh
COPY nginx-transcoder/rtmp-transcode.sh /usr/local/bin/rtmp-transcode.sh
COPY nginx-transcoder/dash-package.sh /usr/local/bin/dash-package.sh
COPY nginx-transcoder/dash-end.sh /usr/local/bin/dash-end.sh
COPY nginx-transcoder/loudness-meter.sh /usr/local/bin/loudness-meter.sh
COPY nginx-transcoder/ssl-options/ /etc/ssl-options
RUN chmod +x nginx-letsencrypt && \
    chmod +x certbot.sh && \
    chmod +x /usr/local/bin/direct-dash-gate.sh /usr/local/bin/rtmp-transcode.sh /usr/local/bin/dash-end.sh /usr/local/bin/loudness-meter.sh

#CMD rm -rf /opt/data && mkdir -p /opt/data/dash && chown nginx /opt/data/dash && chmod 777 /opt/data/dash && mkdir -p /www && \
#  envsubst "$(env | sed -e 's/=.*//' -e 's/^/\$/g')" < \
#  /etc/nginx/nginx.conf.template > /etc/nginx/nginx.conf && \
#nginx
# SSL usage
ENTRYPOINT ["./nginx-letsencrypt"]
