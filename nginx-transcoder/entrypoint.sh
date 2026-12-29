#!/bin/sh
# Create a self signed default certificate, so Ngix can start before we have
# any real certificates.

#Ensure we have folders available

# DASH manifest filename. This is the ONLY variable component of the ffmpeg
# output path in either transcoder config (nginx-no-ssl.conf / nginx.conf), so
# it is defaulted and validated HERE, before nginx starts and before either
# envsubst call below. It must be exported: the envsubst whitelist is derived
# from `env`, so an unexported value would leave the literal ${DASH_NAME} in the
# rendered config and ffmpeg would write a file the player never fetches. It is
# sourced only from the container environment (compose/.env), never from the
# network; rejecting '.' and '/' makes '..' and absolute paths unrepresentable.
DASH_NAME="${DASH_NAME:-hoast_demo}"
case "$DASH_NAME" in
    ''|*[!A-Za-z0-9_-]*)
        echo "[earshot] DASH_NAME must be a non-empty [A-Za-z0-9_-]+ string (got: $DASH_NAME)" >&2
        exit 1 ;;
esac
export DASH_NAME

# Codec of the silent stereo keep-alive track that every transcoder line adds
# (nginx-no-ssl.conf explains why the track exists). All three tracks must land
# in ONE container, and the muxers disagree about what they accept: WebM refuses
# AAC at header time ("Only VP8 or VP9 or AV1 video and Vorbis or Opus audio ...
# are supported for WebM") and takes the whole transcode down with it, while
# Safari's MSE refuses Opus-in-fMP4, which is the surface dash.js asks.
#
# So AAC is chosen ONLY when FFMPEG_FLAGS pins every stream to fMP4 with an
# explicit -dash_segment_type mp4, which is what the committed default does.
# Anything else gets Opus, because dashenc's per-stream "auto" typing (also the
# behaviour when -dash_segment_type is absent) picks a container per codec: with
# VP9 video it writes init-stream0.webm and init-stream1.webm for video and the
# Opus programme, and an AAC keep-alive would land beside them in
# init-stream2.m4s - a mixed-container manifest, which this project forbids and
# which was measured, not assumed. Opus is muxable in both containers, so it can
# never split the manifest whatever dashenc decides.
#
# Decided here, once, so the exec sites cannot disagree; exported for the same
# reason as DASH_NAME above. scripts/test-pipeline.sh mirrors this rule to know
# which codec to assert, so the two must be changed together.
#
# The flags are read word by word, split on whitespace as the exec sites split
# them, and the value is the word after -dash_segment_type, the last one
# winning as in ffmpeg. A text match on " -dash_segment_type mp4 " missed the
# same flags written with two spaces or a tab between the words. Globbing is
# off while splitting, so a word such as 0:a? is not matched against files.
seg_type='' seg_dur='' win_size='' prev=''
set -f
for word in ${FFMPEG_FLAGS:-}; do
    [ "$prev" = -dash_segment_type ] && seg_type=$word
    [ "$prev" = -seg_duration ] && seg_dur=$word
    [ "$prev" = -window_size ] && win_size=$word
    prev=$word
done
set +f
case "$seg_type" in
    mp4) KEEPALIVE_CODEC=aac ;;
    *)   KEEPALIVE_CODEC=libopus ;;
esac
export KEEPALIVE_CODEC

# Who writes the live manifest (dash-package.sh says what each choice means).
# GPAC writes fragmented MP4 only, so it needs -dash_segment_type mp4, as in
# the committed default; WebM output needs ffmpeg's DASH muxer. GPAC takes the
# segment duration and the time-shift buffer from the same DASH options the
# ffmpeg muxer reads, with ffmpeg's defaults when they are absent (5 s
# segments, every segment kept), so one FFMPEG_FLAGS means the same output
# timing under either packager. The settings go to a file because nginx-rtmp
# starts the RTMP transcoder with an empty environment.
PACKAGER="${PACKAGER:-ffmpeg}"
case "$PACKAGER" in
    ffmpeg) ;;
    gpac)
        if [ "$seg_type" != mp4 ]; then
            echo "[earshot] PACKAGER=gpac writes fragmented MP4 only: FFMPEG_FLAGS must carry -dash_segment_type mp4 (got: ${seg_type:-none})" >&2
            exit 1
        fi ;;
    *)
        echo "[earshot] PACKAGER must be ffmpeg or gpac (got: $PACKAGER)" >&2
        exit 1 ;;
esac
# How nginx-rtmp stops the RTMP transcoder when its publisher leaves (the
# exec_kill_signal line in both nginx configurations). Under ffmpeg's packager
# SIGTERM: ffmpeg then writes its last segment and the final, static manifest
# (ISO/IEC 23009-1:2019 5.4.1); after SIGKILL, nginx-rtmp's default, players
# were left with a dynamic manifest promising segments that never came.
# Under GPAC SIGKILL stays: a terminated ffmpeg went on writing into the FIFO
# for longer than the 3 s the next run waits for it, so that run stopped the
# old GPAC (measured 2026-12-22: first segment after 20 s instead of 16, and a
# run lost with "no init segments"). The likely cause is that ffmpeg runs a
# few seconds ahead of the wall clock while GPAC reads at wall-clock pace.
case "$PACKAGER" in
    gpac) EXEC_KILL_SIGNAL=kill ;;
    *) EXEC_KILL_SIGNAL=term ;;
esac
export EXEC_KILL_SIGNAL
seg_dur=${seg_dur:-5} win_size=${win_size:-0}
case "$seg_dur$win_size" in
    *[!0-9.]*)
        echo "[earshot] -seg_duration and -window_size in FFMPEG_FLAGS must be numbers (got: $seg_dur, $win_size)" >&2
        exit 1 ;;
esac
tsb=$(awk -v d="$seg_dur" -v w="$win_size" 'BEGIN{ if (w+0 > 0) print d*w; else print -1 }')

# The manifest's ProgramInformation under PACKAGER=gpac: DASH_TITLE is its
# Title and DASH_INFO its moreInformationURL. Left alone, GPAC writes
# "<name>.mpd generated by GPAC" and https://gpac.io there, and it cannot
# leave the address out (an empty value comes out as moreInformationURL="").
# ffmpeg's DASH muxer is given neither, so under PACKAGER=ffmpeg the manifest
# keeps its empty ProgramInformation and these two settings change nothing.
# They reach GPAC in an option file (dash-package.sh says why), one option to
# a line, where a line runs to its end except at a doubled colon: GPAC ends
# the value there and reads the rest as further options (measured: the title
# A::B came out as A). It also drops a file that is not UTF-8, and reads at
# most 2000 bytes of a line.
DASH_TITLE="${DASH_TITLE:-Ambisonic Box}"
DASH_INFO="${DASH_INFO:-https://github.com/mormegil6/ambisonic-box}"
case "$DASH_TITLE" in
    *[[:cntrl:]]*)
        echo "[earshot] DASH_TITLE must be one line of text without control characters" >&2
        exit 1 ;;
    *::*)
        echo "[earshot] DASH_TITLE must not contain two colons in a row, which GPAC reads as the end of the value (got: $DASH_TITLE)" >&2
        exit 1 ;;
esac
if [ "${#DASH_TITLE}" -gt 500 ]; then
    echo "[earshot] DASH_TITLE may be at most 500 characters long" >&2
    exit 1
fi
# musl's iconv reports no error for a byte that is not UTF-8 and leaves it
# out, so the text is compared with what comes back.
if [ "$(printf '%s' "$DASH_TITLE" | iconv -f UTF-8 -t UTF-8 2>/dev/null)" != "$DASH_TITLE" ]; then
    echo "[earshot] DASH_TITLE must be UTF-8 text" >&2
    exit 1
fi
case "$DASH_INFO" in
    *[!!-~]*|*::*)
        echo "[earshot] DASH_INFO must be an address in printable ASCII without spaces and without two colons in a row (got: $DASH_INFO)" >&2
        exit 1 ;;
    http://?*|https://?*) ;;
    *)
        echo "[earshot] DASH_INFO must be an http:// or https:// address (got: $DASH_INFO)" >&2
        exit 1 ;;
esac
if [ "${#DASH_INFO}" -gt 500 ]; then
    echo "[earshot] DASH_INFO may be at most 500 characters long" >&2
    exit 1
fi
# The address the live manifest gives players for the time (its UTCTiming
# element, urn:mpeg:dash:utc:http-xsdate:2014): nginx answers /time on this
# host. ISO/IEC 23009-1 5.8.5.7 wants an absolute http:// or https:// URL
# there, so a public deployment sets its own, e.g. https://example.org/time;
# the default /time, which dash.js resolves against the manifest's address,
# is for a stack without a public name. Neither packager fetches it: ffmpeg
# never does, and GPAC is told not to (utcs=xsd@local@, patch 06).
DASH_UTC_URL="${DASH_UTC_URL:-/time}"
case "$DASH_UTC_URL" in
    *[!!-~]*|*::*|*[\"\'\<\>\&\\\`]*)
        echo "[earshot] DASH_UTC_URL must be an address in printable ASCII without spaces, quotes, < > & \\ \` and two colons in a row (got: $DASH_UTC_URL)" >&2
        exit 1 ;;
    http://?*|https://?*|/*) ;;
    *)
        echo "[earshot] DASH_UTC_URL must be an http:// or https:// address, or a path starting with / (got: $DASH_UTC_URL)" >&2
        exit 1 ;;
esac
if [ "${#DASH_UTC_URL}" -gt 500 ]; then
    echo "[earshot] DASH_UTC_URL may be at most 500 characters long" >&2
    exit 1
fi
# packager.env is read by a shell, so the texts go in between single
# quotes, with every single quote of their own written as '\''.
shq() { printf "'"; printf '%s' "$1" | sed "s/'/'\\\\''/g"; printf "'"; }
mkdir -p /etc/earshot
{
    printf 'PACKAGER=%s\nDASH_SEGDUR=%s\nDASH_TSB=%s\n' "$PACKAGER" "$seg_dur" "$tsb"
    printf 'DASH_TITLE=%s\nDASH_INFO=%s\n' "$(shq "$DASH_TITLE")" "$(shq "$DASH_INFO")"
    printf 'DASH_UTC_URL=%s\n' "$(shq "$DASH_UTC_URL")"
} > /etc/earshot/packager.env
chmod 644 /etc/earshot/packager.env
# GPAC's state file and the per-run FIFOs. Emptied at every start together
# with the DASH folder: a new container start is a new manifest.
# The folder is nginx's from the second start of a container on. Root may not
# delete in it without CAP_DAC_OVERRIDE, which a hardened container drops, so
# root takes it back first. State left from before a restart would put the next
# show on the old show's availabilityStartTime: players then ask for segments
# that do not exist (measured 2026-12-27 after a reboot of the host).
if ! { mkdir -p /var/lib/earshot && chown root /var/lib/earshot &&
       find /var/lib/earshot -mindepth 1 -delete && chown nginx /var/lib/earshot; }; then
    echo "[earshot] cannot empty /var/lib/earshot, the packager's state of the last start" >&2
    exit 1
fi
unset seg_type seg_dur win_size tsb prev word
unset -f shq

# The token every RTMP publish must carry (nginx-no-ssl.conf, /auth), as
# ?token= or as a relay's tcUrl. It is pasted into nginx's config between
# single quotes and arrives in the tcUrl field escaped by nginx-rtmp, so only
# characters that need neither are accepted. Empty leaves publishing open.
case "${RTMP_AUTH_TOKEN:-}" in
    '')
        echo "[earshot] RTMP_AUTH_TOKEN is empty: any client that reaches RTMP port ${RTMP_PORT:-1935} can publish" >&2 ;;
    *[!A-Za-z0-9._~-]*)
        echo "[earshot] RTMP_AUTH_TOKEN may contain only letters, digits and . _ ~ -" >&2
        exit 1 ;;
esac
# It is also a key of the rate limit's map, whose hash buckets hold 256 bytes.
if [ "${#RTMP_AUTH_TOKEN}" -gt 200 ]; then
    echo "[earshot] RTMP_AUTH_TOKEN may be at most 200 characters long" >&2
    exit 1
fi

# The manifest's suggestedPresentationDelay, in whole seconds: how far behind
# the live edge a DASH player is asked to play. ffmpeg's DASH muxer writes the
# last segment's duration there unless told otherwise, which puts a player at
# the very edge, where it gap-jumps into segments that are not written yet.
# 30 s is what this image has always published (it was a build-time floor,
# DASH_SPD_FLOOR, patched into the muxer up to FFmpeg 7.1; FFmpeg 9.1 has the
# -suggested_presentation_delay option, so it is a run-time setting now, the
# way packagers expose it). 0 gives ffmpeg's own value, the segment duration;
# under PACKAGER=gpac, 0 leaves the attribute out.
# Validated and exported here, before the envsubst calls below, for the same
# reasons as DASH_NAME: nginx-rtmp starts the RTMP transcoder with an empty
# environment, so the value reaches rtmp-transcode.sh as an argument, and
# direct-dash-gate.sh reads it from the environment it inherits.
DASH_SPD="${DASH_SPD:-30}"
case "$DASH_SPD" in
    ''|*[!0-9]*)
        echo "[earshot] DASH_SPD must be a whole number of seconds, 0 or more (got: $DASH_SPD)" >&2
        exit 1 ;;
esac
# ffmpeg takes at most 2147483647 seconds here, and a larger value would make
# every transcoder start fail with no manifest. Leading zeros are dropped first
# so the length check counts only significant digits.
DASH_SPD="${DASH_SPD#"${DASH_SPD%%[!0]*}"}"; DASH_SPD="${DASH_SPD:-0}"
if [ "${#DASH_SPD}" -gt 10 ] || [ "$DASH_SPD" -gt 2147483647 ]; then
    echo "[earshot] DASH_SPD must be at most 2147483647 seconds (got: $DASH_SPD)" >&2
    exit 1
fi
export DASH_SPD

if [ "$SSL_ENABLED" = true ] ; then

	if [ "$DOMAIN" = "" ]; then
		echo "Cannot start Earshot"
		echo "Please make sure you have configured your environment correctly."
		echo "The following environment variable was not set: DOMAIN"
		exit -1;
	fi
	if [ "$EMAIL" = "" ]; then
		echo "Cannot start Earshot"
		echo "Please make sure you have configured your environment correctly."
		echo "The following environment variable was not set: EMAIL"

		exit -1;
	fi

	echo "Running Earshot in SSL mode"

	if [[ ! -f /usr/share/nginx/certificates/fullchain.pem ]];then
	    mkdir -p /usr/share/nginx/certificates
	fi

	### If certificates don't exist yet we must ensure we create them to start nginx
	if [[ ! -f /usr/share/nginx/certificates/fullchain.pem ]]; then
	    openssl genrsa -out /usr/share/nginx/certificates/privkey.pem 4096
	    openssl genrsa -out /usr/share/nginx/certificates/privkey.pem 4096
	    openssl req -new -key /usr/share/nginx/certificates/privkey.pem -out /usr/share/nginx/certificates/cert.csr -nodes -subj \
	    "/C=PT/ST=World/L=World/O=${DOMAIN:-example.org}/OU=${DOMAIN:-example.org} lda/CN=${DOMAIN:-example.org}/EMAIL=${EMAIL:-info@example.org}"
	    openssl x509 -req -days 365 -in /usr/share/nginx/certificates/cert.csr -signkey /usr/share/nginx/certificates/privkey.pem -out /usr/share/nginx/certificates/fullchain.pem
	fi



	mkdir -p /opt/data/dash && (find /opt/data/dash -mindepth 1 ! -name '.gitkeep' -delete 2>/dev/null || true) && chown nginx /opt/data/dash && chmod 777 /opt/data/dash && mkdir -p /www && \
	  envsubst "$(env | sed -e 's/=.*//' -e 's/^/\$/g')" < \
	  /etc/nginx/nginx.conf.template > /etc/nginx/nginx.conf
	### Send certbot Emission/Renewal to background
	$(while :; do /certbot.sh; sleep "${RENEW_INTERVAL:-12h}"; done;) &

	### Check for changes in the certificate (i.e renewals or first start) and send this process to background
	$(while inotifywait -e close_write /usr/share/nginx/certificates; do nginx -s reload; done) &

else
	echo "Running Earshot without SSL (connections will be insecure)"
	mkdir -p /opt/data/dash && (find /opt/data/dash -mindepth 1 ! -name '.gitkeep' -delete 2>/dev/null || true) && chown nginx /opt/data/dash && chmod 777 /opt/data/dash && mkdir -p /www && \
	  envsubst "$(env | sed -e 's/=.*//' -e 's/^/\$/g')" < \
	  /etc/nginx/nginx-no-ssl.conf.template > /etc/nginx/nginx.conf
fi

# The transcoders' shared log. BOTH root (this script, before nginx starts
# and drops privilege) and nginx (the RTMP relay's exec line and every
# su-wrapped direct listener below) append to it, and root here has no
# CAP_DAC_OVERRIDE (cap_add omits it, same reason the DASH directory above
# needs its own chmod 777) - so whichever uid creates the file first locks
# the OTHER one out with "Permission denied" (found live testing the direct
# listener's gate, 2026-08-09: chown'ing it to nginx just moved the failure
# onto this script's own first echo). chmod 666, not chown: permission bits
# sidestep the ownership question entirely.
#
# Rotated at start and then daily, keeping one previous file, on every
# configuration: the RTMP relay writes here whether or not the direct
# listeners run. The log holds every publisher's stream name (ffmpeg prints
# its input URL), and /tmp here survives a container restart, so unrotated
# it kept every name for the life of the container, which can be months,
# against a privacy notice that promises connection details are kept for
# days. At start nothing is writing yet, so the file is renamed and the run
# that just crashed stays readable in .1. The daily turn copies and then
# empties the file in place instead: a transcoder that is running keeps its
# stderr open, and after a rename it would go on writing into .1 while
# telemetry's encoder probe (collect.py, tail of this file) read an empty
# new file and fell silent until the transcoder restarted, the demo loop
# being one that never does. Every writer appends (2>>), so after the
# truncate it writes at the new end of the same file. Lines written between
# the copy and the truncate are lost, which this log can afford.
LOG=/tmp/nginx_rtmp_ffmpeg_log
[ -f "$LOG" ] && mv -f "$LOG" "$LOG.1"
touch "$LOG" && chmod 666 "$LOG"
( while :; do
	sleep 86400
	cp "$LOG" "$LOG.1" && : > "$LOG"
done ) &

# ---- SRT direct-DASH listeners --------------------------------------------
# Design: docs/srt-direct-dash-design.md in the deployment repo. The owner SRT
# gateway can feed raw mpegts here instead of republishing over RTMP/FLV, which
# deletes the FLV hop's forced 16-ch AAC re-encode (measured at 59 % of a core
# at 20 Mbps) AND one lossy audio generation (OBS AAC -> gateway AAC -> Opus
# becomes OBS AAC -> Opus).
#
# THIS ffmpeg on purpose: the PCE-aware decode and the presentation delay
# (DASH_SPD, above) are set up in this image, and /opt/data/dash tolerates exactly
# one writer, which this container already is. Fixed-layout listeners rather
# than one parameterised one, because the join filter depends on the probed
# track count and the MP4 codec tag depends on the probed video codec, and
# dumb listeners beat a smart handshake. The port carries both:
#   9100 - 4x4ch tracks (3rd order), joined to hexadecagonal, H.264 (avc1)
#   9101 - 1x4ch track  (1st order), passthrough map,         H.264 (avc1)
#   9102 - 4x4ch tracks (3rd order), joined to hexadecagonal, H.265 (hvc1)
#   9103 - 1x4ch track  (1st order), passthrough map,         H.265 (hvc1)
# An older gateway only ever dials 9100/9101, so those two keep their exact
# former meaning and a version-skewed deployment loses H.265 rather than
# breaking H.264.
# Ports are compose-internal only; nothing publishes them. socat accepts one
# connection, hands it to the peer-IP gate, and the ffmpeg that gate execs
# transcodes until EOF and exits; the loop re-arms it. Idle
# listeners cost nothing. Audio bitrates follow the gateway's 96 kbit/s per
# channel rule, which the RTMP relay applies too (rtmp-transcode.sh).
# The join map is derived from THIS ffmpeg's own layout table, exactly as the
# gateway's build_join_map() does: merged channel g IS track g/4's channel g%4.
if [ "${SRT_DIRECT_LISTENERS:-1}" = "1" ]; then
	JOIN_MAP=$(ffmpeg -hide_banner -layouts 2>/dev/null | awk '$1=="hexadecagonal"{n=split($2,a,"+");s="";for(i=0;i<16;i++){t=int(i/4);o=i%4;s=s sprintf("%s%d.%d-%s",(i?"|":""),t,o,a[i+1])};print s}')
	# Needed by direct-dash-gate.sh, a SEPARATE process this script only
	# execs (via socat's SYSTEM: address) - a plain shell variable would not
	# reach it. FFMPEG_FLAGS is already a real container env var (compose
	# `environment:`), so it needs no export here.
	export JOIN_MAP
	if [ -n "$JOIN_MAP" ]; then
		# Plain ( ... ) & subshells, NOT the $( ... ) & idiom the certbot lines
		# above use: on this image's shell the substitution variant survived
		# exactly one ffmpeg exit and then died silently, leaving no listener
		# and no log line. Each re-arm logs itself so a dead loop can never be
		# silent again.
		# AS NGINX, not root, and it is load-bearing: the hardened container
		# drops capabilities, so root has no CAP_DAC_OVERRIDE and CANNOT
		# overwrite the nginx-owned 644 files the RTMP relay's children write
		# into the same tree - found live as "Could not write header ...
		# Permission denied" whenever the relay had written first. One uid for
		# every dash writer makes takeover symmetric in both directions.
		# socat fronts each port and gates on the connecting peer's real IP
		# (direct-dash-gate.sh) before any byte reaches ffmpeg - closes the
		# "compose-network reachability is the entire gate" hole found in the
		# guest-direct-dash design review (BLOCKER 2, 2026-08-09): an admitted
		# caller's slot could otherwise be stolen by whichever TCP connection
		# to the port happened to land first, with child_exit then memoizing
		# the INNOCENT admitted caller while the squatter's un-probed bytes
		# flow under its identity. The gate script, once it confirms the
		# peer, execs into the same ffmpeg this port always ran (one script
		# serves every port, keyed on the argument). socat stays in the media
		# path: it holds the TCP connection and copies its bytes into
		# ffmpeg's stdin through a socket pair, which is also what lets the watchdog
		# below end a wedged session by killing socat. socat exits after
		# exactly one connection (matching ffmpeg's former -listen 1), so the existing
		# re-arm loop below is unchanged; a rejected connection also ends the
		# socat process (the gate script exits without exec'ing ffmpeg), so a
		# hostile prober cannot wedge the port by connecting and going silent
		# - it is indistinguishable from one failed accept cycle.
		# One listener per (track count, video codec) pair, because the port
		# is what tells the gate script which -tag:v to use and the tag
		# cannot be deferred to ffmpeg (rationale in direct-dash-gate.sh).
		# The subshell forks with the loop variable's CURRENT value, so each
		# arming loop keeps its own port; nothing here depends on the loop
		# still running. Parsed with parameter expansion rather than `set --`
		# on purpose: this script's positional parameters are not ours to
		# clobber.
		for spec in 9100:4x4:H.264 9101:1x4:H.264 9102:4x4:H.265 9103:1x4:H.265; do
			p=${spec%%:*}
			rest=${spec#*:}
			shape=${rest%%:*}
			vcodec=${rest#*:}
			( while :; do
				echo "[direct-dash] $p ($shape $vcodec) listening" >> /tmp/nginx_rtmp_ffmpeg_log
				su -s /bin/sh nginx -c "socat -u TCP-LISTEN:$p,reuseaddr SYSTEM:'/usr/local/bin/direct-dash-gate.sh $p'" >> /tmp/nginx_rtmp_ffmpeg_log 2>&1
				sleep 1
			done ) &
		done
		# Watchdog for a WEDGED listener: an abruptly killed feeder can leave
		# the accepting process holding a CLOSE_WAIT socket it never reads
		# (observed live 2026-08-09 against the former direct ffmpeg listener:
		# nine threads asleep, none in a read, an hour after the peer died),
		# and with single-accept semantics that bricks the port until the
		# process dies - every new session then fails with "Connection
		# refused" and the operator sees an unexplained OBS error. socat now
		# holds the raw socket instead of ffmpeg (see the gate above), so this
		# watchdog targets socat's own cmdline (`TCP-LISTEN:910N`, unique per
		# port and present nowhere else); killing it closes the pipe, and
		# ffmpeg on the far end exits cleanly on EOF. A read-timeout on the
		# socket would NOT have fired on the original wedge (no thread was in
		# a read), so the detector is the socket state itself, not a timeout.
		# A healthy session end also passes through CLOSE_WAIT briefly while
		# the trailer flushes, so only a state persisting across a 10 s
		# recheck is treated as wedged; killing during a slow flush would
		# only cost a trailer the next session rewrites anyway. Runs as
		# nginx, same uid as the listeners, because root in this hardened
		# container has no CAP_KILL over another uid.
		su -s /bin/sh nginx -c '
		while :; do
			sleep 15
			for port in 9100 9101 9102 9103; do
				if netstat -tn 2>/dev/null | grep ":$port" | grep -q CLOSE_WAIT; then
					sleep 10
					if netstat -tn 2>/dev/null | grep ":$port" | grep -q CLOSE_WAIT; then
						echo "[direct-dash] watchdog: killing wedged :$port listener (CLOSE_WAIT persisted)" >> /tmp/nginx_rtmp_ffmpeg_log
						# Pattern BUILT AT RUNTIME from the port number on
						# purpose. Written as a literal it also matched this
						# watchdog loop own command line (the old for-list
						# held the strings TCP-LISTEN:9100 and 9101), so the
						# first activation killed the watchdog itself and
						# wedge recovery worked at most once per container.
						# With the variable unexpanded in our own cmdline we
						# cannot match ourselves. NOTE: this whole block is
						# single-quoted for su, so no apostrophes in here.
						pkill -9 -f "socat -u TCP-LISTEN:$port"
					fi
				fi
			done
			# SECOND DETECTOR: an ORPHANED transcoder. When socat exits but
			# its exec-ed ffmpeg does not notice the peer is gone, the ffmpeg
			# is reparented to PID 1 and lingers - measured at over 4 minutes
			# on the box after a caller was cut off abruptly, still holding
			# the DASH tree open. The port itself is fine (socat re-armed), so
			# the CLOSE_WAIT check above cannot see it, and retargeting that
			# check onto socat is what removed the old coverage of this case.
			# A direct-listener ffmpeg is identifiable without ambiguity: it
			# reads pipe:0 and its parent is init. The RTMP relay transcoders
			# are children of nginx and read rtmp://, so they can never match.
			# Identify by /proc/PID/comm, NEVER by matching the cmdline: this
			# watchdog IS a shell whose own command line contains the whole
			# text of these checks, so any literal it greps for (a process
			# name, an ffmpeg flag) appears in its own cmdline and it kills
			# itself. That has now happened twice, by two different literals -
			# comm is the only identifier a shell cannot accidentally carry.
			for d in /proc/[0-9]*; do
				pid=${d#/proc/}
				[ -r "$d/comm" ] && [ -r "$d/status" ] || continue
				[ "$(cat "$d/comm" 2>/dev/null)" = "ffmpeg" ] || continue
				ppid=$(awk "/^PPid:/{print \$2}" "$d/status" 2>/dev/null)
				[ "$ppid" = "1" ] || continue
				echo "[direct-dash] watchdog: killing orphaned transcoder pid $pid (no feeder, reparented to init)" >> /tmp/nginx_rtmp_ffmpeg_log
				kill -9 "$pid" 2>/dev/null
			done
		done' &
		echo "SRT direct-DASH listeners armed on :9100 (4x4 H.264), :9101 (1x4 H.264), :9102 (4x4 H.265) and :9103 (1x4 H.265), peer-IP gated, CLOSE_WAIT watchdog on all four"
	else
		echo "SRT direct-DASH listeners DISABLED: no hexadecagonal layout in this ffmpeg"
	fi
fi

# ---- programme loudness ------------------------------------------------------
# loudness-meter.sh measures the live programme's W channel (BS.1770) from the
# DASH output and writes loudness.json next to the manifest, for the player's
# loudness normalisation. As nginx, the one uid that writes the dash tree (see
# the listeners above). Outside the transcode on purpose: if it fails, the
# stream does not notice. LOUDNESS_METER=0 turns it off; the player then leaves
# live levels as they are.
if [ "${LOUDNESS_METER:-1}" = "1" ]; then
	( while :; do
		su -s /bin/sh nginx -c /usr/local/bin/loudness-meter.sh >> /tmp/nginx_rtmp_ffmpeg_log 2>&1
		echo "[loudness] meter exited, restarting" >> /tmp/nginx_rtmp_ffmpeg_log
		sleep 5
	done ) &
fi

nginx
