# Sourced by rtmp-transcode.sh and direct-dash-gate.sh: who writes the live
# manifest.
#
# PACKAGER=ffmpeg (the default): ffmpeg's DASH muxer writes the segments and the
# manifest, as it always has. It writes exactly one Period, so every encoder
# run starts a new manifest with a new availabilityStartTime, and a player has
# to notice the restart by that.
#
# PACKAGER=gpac: ffmpeg writes fragmented MP4 into a FIFO and GPAC's dasher
# makes the DASH output from it. Every encoder run is one Period of the same
# manifest (DASH-IF IOP 4.4.3.3 and 4.8.3, ISO/IEC 23009-1 5.3.2): the address
# and the availabilityStartTime stay as they were when the container started,
# and a restart adds a Period whose start is the wall-clock time it began. The
# Periods are tied together by a GPAC state file that lives as long as the
# container (entrypoint.sh wipes it with the DASH folder). A run that ends
# early gets its Period@duration from the media it wrote (an Early Terminated
# Period), and GPAC removes Periods and segments that leave the time-shift
# buffer.
#
# The settings come from /etc/earshot/packager.env, which entrypoint.sh writes
# from FFMPEG_FLAGS and DASH_SPD, because nginx-rtmp starts the RTMP transcoder
# with an empty environment.
#
# ONE WRITER. A new run stops the GPAC process of the run before it, if that
# is still writing (a takeover), before it allocates its Period: two dashers on
# one state file and one manifest would overwrite each other's Periods. The
# old ffmpeg then fails on its closed FIFO and exits.
#
# THE PROCESS TREE. The script that sources this file starts GPAC in the
# background and then execs ffmpeg, so the process nginx-rtmp or socat started
# is still ffmpeg itself (the orphan watchdog in entrypoint.sh and the
# dashboard both look for it by name). When ffmpeg ends, GPAC reads the end of
# the FIFO, writes the run's last segments and its Period@duration, and exits.

DASH_STATE_DIR=/var/lib/earshot
PACKAGER=ffmpeg
DASH_SEGDUR=5
DASH_TSB=-1
[ -r /etc/earshot/packager.env ] && . /etc/earshot/packager.env

# dash_encode_flags WORD...: prints the words of FFMPEG_FLAGS without ffmpeg's
# DASH muxer options and their values, which the MP4 muxer would refuse.
# The segment duration and the time-shift buffer they set reach GPAC through
# packager.env instead. Every option listed here takes a value.
dash_encode_flags() {
    _out='' _skip=0
    for _w do
        if [ "$_skip" = 1 ]; then _skip=0; continue; fi
        case "$_w" in
            -window_size|-extra_window_size|-seg_duration|-frag_duration|-frag_type|\
            -use_template|-use_timeline|-single_file|-single_file_name|-dash_segment_type|\
            -init_seg_name|-media_seg_name|-utc_timing_url|-suggested_presentation_delay|\
            -method|-http_user_agent|-http_persistent|-hls_playlist|-hls_master_name|\
            -streaming|-timeout|-index_correction|-format_options|-global_sidx|\
            -mpd_profile|-lhls|-ldash|-master_m3u8_publish_rate|-write_prft|\
            -target_latency|-min_playback_rate|-max_playback_rate|-update_period|\
            -remove_at_exit|-adaptation_sets)
                _skip=1 ;;
            *) _out="$_out $_w" ;;
        esac
    done
    printf '%s\n' "$_out"
}

# dash_now: the wall clock in seconds with three decimals. busybox date has no
# sub-second format; adjtimex reads the kernel clock without privilege.
dash_now() {
    adjtimex 2>/dev/null | awk '/time.tv_sec/{s=$2} /time.tv_usec/{u=$2} END{if (s) printf "%d.%03d\n", s, u/1000}'
}

# dash_period_start MPD: seconds from the manifest's availabilityStartTime to
# now, the start of the Period about to begin. Empty for the first run, which
# GPAC starts at 0. GPAC would otherwise start a new Period where the previous
# one ended, as if no time had passed between the runs.
dash_period_start() {
    [ -s "$DASH_STATE_DIR/state.xml" ] && [ -s "$1" ] || return 0
    _ast=$(sed -n 's/.*availabilityStartTime="\([^"]*\)".*/\1/p' "$1" | head -n 1)
    _ast=${_ast%Z}
    [ -n "$_ast" ] || return 0
    _ms=000
    case "$_ast" in *.*) _ms=$(printf '%s000' "${_ast#*.}" | cut -c1-3) ;; esac
    _sec=$(date -u -D '%Y-%m-%dT%H:%M:%S' -d "${_ast%%.*}" +%s 2>/dev/null) || return 0
    _now=$(dash_now)
    # Without adjtimex, round the start up: a Period placed a little late
    # only makes its segments available a little late, never before they exist.
    [ -n "$_now" ] || _now=$(( $(date +%s) + 1 ))
    # Never before the end of the previous Period. A sender's backlog reaches
    # ffmpeg in a burst after the gateway's probe, so a run's media can run a
    # few seconds ahead of the wall clock and end later than its start plus
    # the time it took; a Period started by the clock alone would then overlap
    # it (measured: 3.9 s after a 60 s SRT push). The end is read from GPAC's
    # state file: the public manifest gives the last Period no duration until
    # the next run's GPAC closes it, so read there the clamp never applied
    # (measured: 3.8 s overlaps with the manifest as the source).
    _prev=$(grep -o '<Period [^>]*>' "$DASH_STATE_DIR/state.xml" | tail -n 1 | awk '
        function secs(v,   h, m, x) { h = m = x = 0
            if (match(v, /[0-9.]+H/)) h = substr(v, RSTART, RLENGTH - 1)
            if (match(v, /[0-9.]+M/)) m = substr(v, RSTART, RLENGTH - 1)
            if (match(v, /[0-9.]+S/)) x = substr(v, RSTART, RLENGTH - 1)
            return h * 3600 + m * 60 + x }
        { st = du = ""
          if (match($0, /start="[^"]*"/)) st = substr($0, RSTART + 7, RLENGTH - 8)
          if (match($0, /duration="[^"]*"/)) du = substr($0, RSTART + 10, RLENGTH - 11)
          if (st != "" && du != "") printf "%.3f\n", secs(st) + secs(du) }')
    awk -v n="$_now" -v s="$_sec" -v m="$_ms" -v p="${_prev:-0}" 'BEGIN{d=n-(s+m/1000); if (d<p) d=p; if (d<0) d=0; printf "%.3f\n", d}'
}

# dash_start_packager OUTDIR NAME SPD: prepares a new run and sets DASH_FIFO,
# the FIFO ffmpeg must write its fragmented MP4 into. NAME.mpd in OUTDIR is the
# public manifest, SPD the suggested presentation delay in seconds (0 leaves
# it out).
#
# GPAC starts only when ffmpeg writes its first bytes, because that is when the
# run's media begins: ffmpeg first analyses its input (a few seconds on either
# route), and a Period started before that would claim those seconds, overlap
# the Period before it, and announce every segment early. The first bytes are
# read off the FIFO, the Period start is taken, and GPAC gets the bytes read so
# far followed by the rest of the FIFO.
dash_start_packager() {
    _dir=$1 _name=$2 _spd=$3
    mkdir -p "$DASH_STATE_DIR" || return 1
    exec 9>"$DASH_STATE_DIR/lock"
    flock 9
    # One writer. A run that has just ended finishes its last segments within
    # a second; one still being fed after 3 s is a takeover and is stopped.
    if [ -s "$DASH_STATE_DIR/gpac.pid" ]; then
        _old=$(cat "$DASH_STATE_DIR/gpac.pid")
        _i=0
        while kill -0 "$_old" 2>/dev/null && [ "$_i" -lt 30 ]; do sleep 0.1; _i=$((_i + 1)); done
        if kill -0 "$_old" 2>/dev/null; then
            echo "[packager] the previous run is still writing (gpac pid $_old), stopping it" >&2
            kill -INT "$_old" 2>/dev/null
            _i=0
            while kill -0 "$_old" 2>/dev/null && [ "$_i" -lt 20 ]; do sleep 0.1; _i=$((_i + 1)); done
            kill -KILL "$_old" 2>/dev/null
        fi
    fi
    _n=$(( $(cat "$DASH_STATE_DIR/run" 2>/dev/null || echo 0) + 1 ))
    echo "$_n" > "$DASH_STATE_DIR/run"
    _run=$(printf 'run%04d' "$_n")
    rm -f "$DASH_STATE_DIR"/run*.fifo "$DASH_STATE_DIR"/run*.head
    DASH_FIFO="$DASH_STATE_DIR/$_run.fifo"
    mkfifo "$DASH_FIFO" || return 1
    # atomic: GPAC rewrites the manifest in place by default, and hoast-player's nginx then
    # serves it truncated (measured: "sendfile() reported ... truncated at 0"); with atomic it
    # writes a .gftmp file and renames it over the manifest
    _opt="dmode=dynamic:segdur=$DASH_SEGDUR:stl:tsb=$DASH_TSB:profile=live:utcs=xsd@/time:atomic"
    [ "$_spd" -gt 0 ] 2>/dev/null && _opt="$_opt:spd=$((_spd * 1000))"
    : > "$DASH_STATE_DIR/gpac.pid"
    (
        exec 9>&- 3<"$DASH_FIFO"
        _head="$DASH_STATE_DIR/$_run.head"
        dd bs=65536 count=1 <&3 >"$_head" 2>/dev/null
        [ -s "$_head" ] || exit 0
        # A newer run began while this ffmpeg was still analysing its input:
        # leave the manifest to it (this ffmpeg then fails on the closed FIFO).
        [ "$(cat "$DASH_STATE_DIR/run")" = "$_n" ] || exit 0
        _ps=$(dash_period_start "$_dir/$_name.mpd")
        echo "[packager] $_run: Period start ${_ps:-0}" >&2
        # -p=0: no GPAC profile, so nothing is read from or written to a home
        # directory, which the RTMP transcoder's empty environment does not
        # name. The sh -c records GPAC's own pid for the next run's check.
        { cat "$_head"; exec cat <&3; } | sh -c 'echo $$ > "$1"; shift; exec "$@"' sh "$DASH_STATE_DIR/gpac.pid" \
            gpac -p=0 -i "-:ext=mp4:alltk:#Period=$_run${_ps:+:#PStart=$_ps}" \
            -o "$_dir/$_name.mpd:$_opt:state=$DASH_STATE_DIR/state.xml:template=$_run-\$RepresentationID\$-\$Init=init\$\$Number\$"
    ) >&2 &
    exec 9>&-
}
