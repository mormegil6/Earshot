#!/bin/sh
# Peer-IP gate for the SRT direct-DASH listeners (:9100-:9103). Invoked by
# socat's SYSTEM: address for the one connection it accepts, with this
# process's own stdin wired to the raw TCP bytes and SOCAT_PEERADDR set to
# the real peer address of that connection. $1 selects which listener this
# is, since one script serves all four.
#
# THE PORT ENCODES THE WHOLE OUTPUT SHAPE - audio track count AND video codec:
#   9100  4x4ch (3rd order) + H.264      9102  4x4ch (3rd order) + H.265
#   9101  1x4ch (1st order) + H.264      9103  1x4ch (1st order) + H.265
# The gateway probes the arriving stream and dials the matching port, which is
# the same "two dumb listeners beat a smart handshake" split the track count
# already used, extended by one dimension. It has to be the port rather than
# anything this script works out for itself, because -tag:v cannot be deferred
# (see below) and probing here would mean buffering the head, which costs the
# exec below - and with it the orphan watchdog, which finds a stranded
# transcoder by comm=ffmpeg AND PPid=1. Put a shell between socat and ffmpeg
# and that detector stops seeing anything, silently.
#
# WHY -tag:v AT ALL, AND WHY IT CANNOT BE ONE FIXED VALUE: MPEG-TS names codecs
# by stream type and MP4 by a four character tag. On -c:v copy into -f dash,
# ffmpeg carries the TS value through to the child MP4 muxer, which rejects it
# ("Tag [27][0][0][0] incompatible with output codec id '27' (avc1)" for H.264,
# "Tag HEVC incompatible with ... (hev1)" for H.265). The tag is there only to
# overwrite that junk. A plain -f mp4 remux picks the right tag unaided; only
# the DASH muxer needs telling, and -tag:v 0 does not clear it. Measured on
# ffmpeg 7.1 on 2026-09-07 and again on this image's ffmpeg 9.1 on 2026-12-12,
# with the same result: h264 needs avc1 and fails with hvc1 or nothing, hevc
# needs hvc1 and fails with avc1 or nothing. hev1 muxes but is wrong twice
# over - dash.js getCodecFamily() does not recognise hev1 as HEVC at all, and
# Apple's HLS authoring spec says SHOULD use hvc1 - and on 9.1 it also leaves
# the manifest's codecs attribute empty. With hvc1, 9.1 writes the full codec
# string (hvc1.1.6.L93.90), where 7.1 wrote a bare "hvc1".
#
# WHY THE PEER CHECK IS TRUSTWORTHY, NOT JUST A CHECK: SOCAT_PEERADDR is the
# kernel's own view of who is on the other end of the socket, and both
# gateway containers (srt-gateway, srt-gateway-owner) run cap_drop: [ALL] -
# no NET_RAW, no NET_ADMIN - so neither one, even fully compromised by
# hostile guest input, can spoof a different container's source IP. This is
# a network-layer identity check, not an application-layer secret that could
# be stolen or replayed, and it needs no coordination with telemetry at all.
#
# Resolved FRESH on every single accept (getent, not a cached list), so a
# gateway container recreate - which changes its IP on this bridge network -
# self-heals within one connection attempt. srt-gateway-owner may not exist
# in this deployment (override-only); a failed lookup just yields no match.
#
# -stats: the dashboard's encoder tile tails this log for speed=/time=, and
# without stats a direct session leaves the PREVIOUS RTMP session's numbers on
# screen as if they were current. -loglevel warning alone suppresses them, so
# it must be explicit here even though the RTMP relay gets them by default.
# (An earlier note here ruled out -stats_period because the fork ran ffmpeg
# 4.3; the Dockerfile pins 9.1 now, and plain -stats is still all the tile
# reads.)
#
# THE anullsrc INPUT, -map 1:a:0, -shortest AND THE :a:0/:a:1 SCOPING are the
# silent stereo keep-alive AdaptationSet, identical in role to the one on the
# RTMP exec line: WebKit suspends a backgrounded <video> that has no decodable
# audio track, Safari drops the 16-channel Opus set as undecodable, and audio
# died about 2 s after a Space switch with nothing else on the element.
# Measured facts, the -shortest termination proof and the option-ordering
# rule live in the comment block above that exec line in nginx-no-ssl.conf;
# the codec (AAC in fMP4, Opus on the WebM opt-in) is KEEPALIVE_CODEC from
# the entrypoint, the same process that exports JOIN_MAP.
#
# ON MATCH: exec straight into the SAME ffmpeg this port always ran. Nothing
# has read this process's stdin yet, so ffmpeg's `-i pipe:0` picks up exactly
# the accepted connection's bytes, and this process BECOMES the transcoder. The
# bytes still pass through socat on the way: it holds the TCP connection and
# copies it into this process's stdin through a socket pair (socat runs without
# nofork in the entrypoint). stdout/stderr are pointed at the
# shared log explicitly, so ffmpeg's own output never rides back over the
# TCP connection the way SYSTEM: would otherwise wire it.
# The programme is Opus channel mapping family 2 (RFC 8486, ambisonic channels in
# ACN order) on both shapes, 16 and 4 channels being full orders; rtmp-transcode.sh
# says why the RTMP route can only do the same for full orders.
# -utc_timing_url writes the manifest's UTCTiming element, the clock a live
# player sets itself by (nginx answers /time; DASH_UTC_URL in the entrypoint
# says which address names it), and the presentation delay
# is DASH_SPD from the entrypoint (it says why); both sit before $FFMPEG_FLAGS,
# as on the RTMP route, so the same option there replaces either. Under
# PACKAGER=gpac both are GPAC's options instead (dash-package.sh).
# ON NO MATCH: exit without touching ffmpeg. socat's single-shot cycle ends
# (indistinguishable from one failed accept), and the entrypoint's own
# re-arm loop has the listener back up within a second.
PORT="$1"
LOG=/tmp/nginx_rtmp_ffmpeg_log

# Decode the port into the two things it stands for. An unknown port is the
# entrypoint's arming loop being wrong, not a peer doing anything, so it is
# resolved BEFORE the peer check: it must not read as a rejected connection.
case "$PORT" in
    9100) SHAPE=4x4; VTAG=avc1 ;;
    9101) SHAPE=1x4; VTAG=avc1 ;;
    9102) SHAPE=4x4; VTAG=hvc1 ;;
    9103) SHAPE=1x4; VTAG=hvc1 ;;
    *)
        echo "[direct-dash] gate script invoked with unknown port '$PORT'" >> "$LOG"
        exit 1
        ;;
esac

for h in srt-gateway srt-gateway-owner; do
    ip=$(getent hosts "$h" 2>/dev/null | awk '{print $1; exit}')
    if [ -n "$ip" ] && [ "$ip" = "$SOCAT_PEERADDR" ]; then
        # The DASH output: ffmpeg's own muxer, or fragmented MP4 into a FIFO
        # that GPAC turns into one Period of the public manifest
        # (dash-package.sh, which also says why the DASH muxer's options are
        # taken out of FFMPEG_FLAGS there). Started only for an admitted peer.
        . /usr/local/bin/dash-package.sh
        flags=$FFMPEG_FLAGS
        if [ "$PACKAGER" = gpac ]; then
            set -f; flags=$(dash_encode_flags $FFMPEG_FLAGS); set +f
            dash_start_packager /opt/data/dash "$DASH_NAME" "${DASH_SPD:-30}" 2>> "$LOG" || exit 1
            exec 1>"$DASH_FIFO"
            dashopts='' outfmt=mp4 out=pipe:1
            # delay_moov, not empty_moov: the moov is written once the first fragment
            # is complete, so it carries the edit lists (the Opus pre-skip, the video's
            # composition delay). With empty_moov there are none and the sound came
            # 15 to 39 ms early against the picture (flash and beep, 2026-12-23).
            muxopts='-movflags +frag_keyframe+delay_moov+default_base_moof'
        else
            exec 1>> "$LOG"
            dashopts="-utc_timing_url $DASH_UTC_URL -suggested_presentation_delay ${DASH_SPD:-30}" outfmt=dash
            out="/opt/data/dash/${DASH_NAME}.mpd" muxopts=''
        fi
        # $dashopts and $flags are split at spaces on purpose, but never
        # expanded as file names: DASH_UTC_URL may hold ? and * (a query
        # string), and /t* would otherwise reach ffmpeg as /tmp. Both audio
        # tracks are tagged zxx, "no linguistic content", for the manifest's
        # @lang (DASH-IF IOP 4.3 3.2.4; rtmp-transcode.sh says more).
        # A NETWORK THAT LOSES DATA. What SRT cannot get back within its latency
        # reaches ffmpeg as a hole in the transport stream, and the programme's
        # 16 channels are four AAC tracks that join puts together by counting
        # samples, not by their times. A frame lost from one track moved its
        # four channels 21 ms against the other twelve until the session ended,
        # with nothing in any log (measured 2026-12-24: 3 packets of 188 bytes
        # cut out, channels 8 to 11 43 ms early from there on). FILL puts
        # silence where a track has a hole of more than 16 ms (a frame is 21.3
        # ms), or drops what overlaps, before the join; first_pts=0 does the
        # same for a track that starts late. It never resamples: sound without
        # holes comes out bit for bit the same. -drop_changed drops a damaged
        # frame that decodes to another channel layout, where ffmpeg would
        # rebuild the filters for it, fail and end the session ("Unknown
        # channel layouts not supported"). No aformat here: the join takes the
        # channels by number, and a layout forced on them would remix a sender
        # that labels its tracks quad.
        FILL=aresample=async=1:min_hard_comp=0.016:first_pts=0
        # -scan_all_pmts 0: start as soon as every stream of the program is known,
        # 0.2 s after the first bytes. The ffmpeg program sets it to 1 for a
        # transport stream unless told otherwise, and then goes on looking for
        # more programs for the whole -analyzeduration. The media that waited
        # meanwhile reached the packager at once, and viewers were 4 s further
        # behind the sender than DASH_SPD says (OBS over SRT, after a reconnect,
        # 2026-12-29). The 10 s stay as the limit for a start that is damaged.
        set -f
        case "$SHAPE" in
            4x4)
                exec ffmpeg -hide_banner -loglevel warning -stats \
                  -analyzeduration 10M -probesize 20M -scan_all_pmts 0 \
                  -drop_changed:a 1 -f mpegts -i pipe:0 \
                  -f lavfi -i anullsrc=r=48000:cl=stereo \
                  -filter_complex "[0:a:0]${FILL}[t0];[0:a:1]${FILL}[t1];[0:a:2]${FILL}[t2];[0:a:3]${FILL}[t3];[t0][t1][t2][t3]join=inputs=4:channel_layout=hexadecagonal:map=${JOIN_MAP}[a]" \
                  -map 0:v:0 -map "[a]" -map 1:a:0 -tag:v "$VTAG" -strict -2 \
                  -c:a:0 libopus -mapping_family:a:0 2 -b:a:0 1536k -shortest \
                  -metadata:s:a:0 language=zxx -metadata:s:a:1 language=zxx \
                  $dashopts $flags -c:a:1 "${KEEPALIVE_CODEC:-aac}" -b:a:1 8k -ac:a:1 2 \
                  -f "$outfmt" $muxopts "$out" 2>> "$LOG"
                ;;
            1x4)
                exec ffmpeg -hide_banner -loglevel warning -stats \
                  -analyzeduration 10M -probesize 20M -scan_all_pmts 0 \
                  -drop_changed:a 1 -f mpegts -i pipe:0 \
                  -f lavfi -i anullsrc=r=48000:cl=stereo \
                  -map 0:v:0 -map 0:a:0 -map 1:a:0 -tag:v "$VTAG" -strict -2 \
                  -filter:a:0 "$FILL" \
                  -c:a:0 libopus -mapping_family:a:0 2 -b:a:0 384k -shortest \
                  -metadata:s:a:0 language=zxx -metadata:s:a:1 language=zxx \
                  $dashopts $flags -c:a:1 "${KEEPALIVE_CODEC:-aac}" -b:a:1 8k -ac:a:1 2 \
                  -f "$outfmt" $muxopts "$out" 2>> "$LOG"
                ;;
        esac
    fi
done

echo "[direct-dash] rejected connection to :$PORT from ${SOCAT_PEERADDR:-unknown} (not a known gateway)" >> "$LOG"
exit 1
