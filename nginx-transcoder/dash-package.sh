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
# Period) in the state file at once, but in the public manifest only when the
# next run's GPAC writes it; until then the manifest stays dynamic with the
# Period open (measured 2026-12-22). GPAC removes Periods and segments that
# leave the time-shift buffer.
#
# The settings come from /etc/earshot/packager.env, which entrypoint.sh writes
# from FFMPEG_FLAGS, DASH_TITLE, DASH_INFO and DASH_UTC_URL, because nginx-rtmp starts the
# RTMP transcoder with an empty environment.
#
# ONE WRITER. A new run stops the GPAC process of the run before it, if that
# is still writing (a takeover), before it allocates its Period: two dashers on
# one state file and one manifest would overwrite each other's Periods. The
# old ffmpeg then fails on its closed FIFO and exits.
#
# THE END OF A SHOW. A show is every run from the first after the container
# start, or after the previous show's end, to the next end. Telemetry ends it
# when the sender stops on purpose (dash-end.sh, dash_end_show below): GPAC's
# dmode=dynlast turns the manifest static, which is the end signal both dash.js
# versions act on, and the next run starts a new show, with a new manifest and
# availabilityStartTime at the same address. A lost connection does not end it.
#
# THE PROCESS TREE. The script that sources this file starts GPAC in the
# background and then execs ffmpeg, so the process nginx-rtmp or socat started
# is still ffmpeg itself (the orphan watchdog in entrypoint.sh and the
# dashboard both look for it by name). When ffmpeg ends, GPAC reads the end of
# the FIFO, writes the run's last segments, records the Period@duration in its
# state file, and exits without writing it into the public manifest.

DASH_STATE_DIR=/var/lib/earshot
PACKAGER=ffmpeg
DASH_SEGDUR=5
DASH_TSB=-1
DASH_TITLE=''
DASH_INFO=''
DASH_UTC_URL=/time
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

# THE FILE NAMES are ffmpeg's (init-streamN, chunk-streamN-NNNNN, N the
# ffmpeg output stream: 0 the video, 1 the programme, 2 the keep-alive),
# behind the run's name: telemetry's segment freshness and viewer count, the
# loudness meter and the test scripts find the streams by them. GPAC would
# number the Representations by track ID (1 to 3, in ffmpeg's -map order);
# DASH_REPS gives them ffmpeg's numbers instead.
DASH_REPS='#Representation=(ID=1)0,(ID=2)1,(ID=3)2'
# dash_template RUN: the dasher's template option for a run's files.
dash_template() {
    printf '%s' "template=$1-\$Init=init-stream\$\$Segment=chunk-stream\$\$RepresentationID\$\$Segment=-\$\$Number%05d\$"
}

# THE TITLE, THE LINK AND THE CLOCK (ProgramInformation's Title and
# moreInformationURL, DASH_TITLE and DASH_INFO, and UTCTiming's address,
# DASH_UTC_URL) go to GPAC in an option file, not in the option string. GPAC
# splits the string at every colon and searches all of it for its own
# keywords, so a text written there is cut or worse (measured with the title
# last and its separator doubled, GPAC's escape: a colon at the end made GPAC
# write no segments, ":gpac:" inside it no manifest). A line of an option file
# that begins with a colon is one option up to the end of the line, colons
# included (measured 2026-12-22: https://h:8443/a:b/time?x=1:2 came out whole
# in UTCTiming, while on the command line GPAC cut it at a:b). The file is
# named without a folder, because GPAC takes ":/" for part of the option
# before it, so GPAC must run in DASH_STATE_DIR.
# dash_program_opts: prints the file's lines.
dash_program_opts() {
    [ -z "$DASH_TITLE" ] || printf ':title=%s\n' "$DASH_TITLE"
    [ -z "$DASH_INFO" ] || printf ':info=%s\n' "$DASH_INFO"
    # local@ (patch 06): written into UTCTiming without being fetched; GPAC
    # cannot fetch https:// here, and a failed fetch drops the element
    printf ':utcs=xsd@local@%s\n' "$DASH_UTC_URL"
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
    # An end was asked for: the run on air (the source this one replaces) is
    # stopped at once, its GPAC writes its last segments, and the show ends
    # before this run begins a new one.
    if dash_end_requested; then
        if dash_show_open; then
            _old=$(cat "$DASH_STATE_DIR/gpac.pid" 2>/dev/null)
            if [ -n "$_old" ] && kill -0 "$_old" 2>/dev/null; then
                kill -INT "$_old" 2>/dev/null
                _i=0
                while kill -0 "$_old" 2>/dev/null && [ "$_i" -lt 30 ]; do sleep 0.1; _i=$((_i + 1)); done
                kill -KILL "$_old" 2>/dev/null
            fi
            _dash_finish_show
        else
            rm -f "$DASH_STATE_DIR/end"
        fi
    fi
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
    # The first run after an end starts a new show: GPAC finds no state and
    # writes a new manifest. The ended show's files stay for 2 minutes, for
    # players still playing out its last seconds (they are a suggested
    # presentation delay behind), and are then removed.
    if [ -e "$DASH_STATE_DIR/ended" ]; then
        rm -f "$DASH_STATE_DIR/ended"
        _old_files=$(cd "$_dir" && ls -d run[0-9]* 2>/dev/null | tr '\n' ' ')
        if [ -n "$_old_files" ]; then
            ( exec 9>&-; sleep 120; cd "$_dir" && rm -f $_old_files ) >/dev/null 2>&1 &
        fi
        echo "[packager] a new show begins" >&2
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
    _opt="segdur=$DASH_SEGDUR:stl:tsb=$DASH_TSB:profile=live:atomic"
    [ "$_spd" -gt 0 ] 2>/dev/null && _opt="$_opt:spd=$((_spd * 1000))"
    dash_program_opts > "$DASH_STATE_DIR/program.opt"
    _opt="$_opt:program.opt"
    # for dash_end_show, which has to call GPAC with the same settings
    printf '%s\n' "$_opt" > "$DASH_STATE_DIR/opts"
    printf '%s\n' "$_dir/$_name.mpd" > "$DASH_STATE_DIR/mpd"
    : > "$DASH_STATE_DIR/gpac.pid"
    (
        exec 9>&- 3<"$DASH_FIFO"
        cd "$DASH_STATE_DIR" || exit 1
        _head="$DASH_STATE_DIR/$_run.head"
        dd bs=65536 count=1 <&3 >"$_head" 2>/dev/null
        [ -s "$_head" ] || exit 0
        # The check that this is still the newest run and the start of its
        # GPAC happen under the lock, until GPAC's pid is recorded. Otherwise
        # a takeover could find gpac.pid empty (this run still analysing),
        # and this run pass its check before the takeover bumps the count:
        # two GPACs on one manifest and state file.
        exec 9>"$DASH_STATE_DIR/lock"
        flock 9
        # A newer run began while this ffmpeg was still analysing its input:
        # leave the manifest to it (this ffmpeg then fails on the closed FIFO).
        [ "$(cat "$DASH_STATE_DIR/run")" = "$_n" ] || exit 0
        _ps=$(dash_period_start "$_dir/$_name.mpd")
        echo "[packager] $_run: Period start ${_ps:-0}" >&2
        # -p=0: no GPAC profile, so nothing is read from or written to a home
        # directory, which the RTMP transcoder's empty environment does not
        # name. The sh -c records GPAC's own pid for the next run's check.
        # Neither side of the pipe keeps fd 9, or GPAC would hold the lock.
        # timeout: GPAC would end the run after 10 s without data. A silent
        # sender is dealt with before GPAC, so a day here, in ms.
        { cat "$_head"; exec cat <&3; } 9>&- | sh -c 'echo $$ > "$1"; shift; exec "$@"' sh "$DASH_STATE_DIR/gpac.pid" \
            gpac -p=0 -i "-:ext=mp4:timeout=86400000:alltk:$DASH_REPS:#Period=$_run${_ps:+:#PStart=$_ps}" \
            -o "$_dir/$_name.mpd:dmode=dynamic:$_opt:state=$DASH_STATE_DIR/state.xml:$(dash_template "$_run")" 9>&- &
        _i=0
        while [ ! -s "$DASH_STATE_DIR/gpac.pid" ] && [ "$_i" -lt 50 ]; do sleep 0.1; _i=$((_i + 1)); done
        exec 9>&-
        wait
    ) >&2 &
    exec 9>&-
}

# Ending a show. Telemetry asks for an end in two ways, both through
# dash-end.sh. When a sender stops on purpose it runs `dash-end.sh`, which
# ends the show at once. When a new source is about to take over (the owner
# or a guest replacing the demo loop), it runs `dash-end.sh --mark` before
# admitting it: that only leaves a request, because the run on air is still
# being stopped, and the new source's run ends the old show before it begins
# (dash_start_packager). Either way the end is done once, under the lock, by
# whoever takes it first; a request older than 2 minutes is ignored.

# dash_request_end: leaves an end request and prints its token.
dash_request_end() {
    mkdir -p "$DASH_STATE_DIR" || return 1
    _tok="$$.$(date +%s)"
    printf '%s\n' "$_tok" > "$DASH_STATE_DIR/end.tmp" && mv -f "$DASH_STATE_DIR/end.tmp" "$DASH_STATE_DIR/end"
    printf '%s\n' "$_tok"
}

# dash_end_requested: true when a fresh end request is waiting (a stale one is
# removed).
dash_end_requested() {
    [ -s "$DASH_STATE_DIR/end" ] || return 1
    _at=$(sed -n 's/.*\.//p' "$DASH_STATE_DIR/end")
    if [ $(( $(date +%s) - ${_at:-0} )) -gt 120 ]; then
        echo "[packager] an end request over 2 minutes old is ignored" >&2
        rm -f "$DASH_STATE_DIR/end"; return 1
    fi
    return 0
}

# dash_show_open: true while there is a show that has not ended.
dash_show_open() {
    [ -s "$DASH_STATE_DIR/state.xml" ] && [ ! -e "$DASH_STATE_DIR/ended" ]
}

# _dash_finish_show: the caller holds the lock and no GPAC is running.
#
# The manifest stays as the last run left it for DASH_END_DELAY seconds
# (default 4, two minimumUpdatePeriods) after its last segment, and only then
# turns static. The delay is for dash.js before 5.2.1: on the switch to static
# it does not read the static manifest (dash.js #4291, fixed by #5077) and
# plays only what it can still fetch from the dynamic one. hoast-player carries
# the fix from v1.7.3 and played to the end at 0 s too (2026-12-24, 8 of 8
# show ends); the delay stays for pages loaded before an upgrade and for other
# players. Measured
# 2026-12-21: dash.js 4.7.4 with its default settings ended 4 to 8 s early at
# delays of 4 to 20 s, 5.3.0 played to the end every time, and hoast-player
# (dash.js 4.7.4) played to the end of the timeline at 4 s, after a takeover and
# after a stop. After the switch the lock is held 4 s more, so a next show cannot
# replace the manifest before players have read the static one.
_dash_finish_show() {
    rm -f "$DASH_STATE_DIR/end"
    sleep "${DASH_END_DELAY:-4}"
    _run=$(printf 'run%04d' "$(cat "$DASH_STATE_DIR/run")")
    _mpd=$(cat "$DASH_STATE_DIR/mpd")
    # dynlast reloads the state and writes the last manifest. It still wants
    # inputs with the run's tracks: the run's init segments, copied first so
    # nothing GPAC writes can land on the files it reads. (The run's first
    # bytes would not do: cut at 64 KiB, they are not a valid MP4 file.)
    _args=''
    for _f in "${_mpd%/*}/$_run"-init-stream*.mp4; do
        [ -s "$_f" ] || continue
        cp "$_f" "$DASH_STATE_DIR/${_f##*/}" && _args="$_args -i $DASH_STATE_DIR/${_f##*/}:$DASH_REPS:#Period=$_run"
    done
    if [ -z "$_args" ]; then
        echo "[packager] cannot end the show: $_run has no init segments" >&2; return 1
    fi
    # GPAC reports the inputs' lack of samples as an error; it is expected here.
    # In DASH_STATE_DIR, where the options name program.opt.
    ( cd "$DASH_STATE_DIR" && gpac -p=0 $_args \
        -o "$_mpd:dmode=dynlast:$(cat "$DASH_STATE_DIR/opts"):state=$DASH_STATE_DIR/state.xml:$(dash_template "$_run")" ) 2>&1 \
        | grep -v 'EOS found but no data sent' >&2
    rm -f "$DASH_STATE_DIR"/run*-init-stream*.mp4
    if ! grep -q 'type="static"' "$_mpd"; then
        echo "[packager] cannot end the show: GPAC left the manifest dynamic" >&2; return 1
    fi
    mv -f "$DASH_STATE_DIR/state.xml" "$DASH_STATE_DIR/state-ended.xml"
    : > "$DASH_STATE_DIR/ended"
    echo "[packager] the show ended after $_run" >&2
    sleep 4
}

# dash_end_show: dash-end.sh without --mark. Returns 0 when the show ended,
# had ended, or another run ended it; 2 when a run is still on air after
# 15 s, in which case the request stays for the next run.
dash_end_show() {
    [ "$PACKAGER" = gpac ] || return 0
    _mine=$(dash_request_end) || return 1
    exec 9>"$DASH_STATE_DIR/lock"
    flock 9
    # Someone else did the end while this waited for the lock. Said aloud, like
    # every other outcome here: telemetry asks again when it hears nothing.
    if [ "$(cat "$DASH_STATE_DIR/end" 2>/dev/null)" != "$_mine" ]; then
        echo "[packager] another request ended the show" >&2
        exec 9>&-; return 0
    fi
    if ! dash_show_open; then
        rm -f "$DASH_STATE_DIR/end"; echo "[packager] no show to end" >&2
        exec 9>&-; return 0
    fi
    # The encoder has stopped; its GPAC writes the last segments and exits.
    _old=$(cat "$DASH_STATE_DIR/gpac.pid" 2>/dev/null)
    _i=0
    while [ -n "$_old" ] && kill -0 "$_old" 2>/dev/null && [ "$_i" -lt 150 ]; do sleep 0.1; _i=$((_i + 1)); done
    if [ -n "$_old" ] && kill -0 "$_old" 2>/dev/null; then
        echo "[packager] a run is still on air (gpac pid $_old); the next run ends the show" >&2
        exec 9>&-; return 2
    fi
    _dash_finish_show; _r=$?
    exec 9>&-
    return $_r
}
