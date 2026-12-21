#!/bin/sh
# Loudness of the live programme, for the player's loudness normalisation.
#
# Reads the programme audio back from the live DASH output (stream 1, the
# ambisonic track) as the muxer writes it, and measures the W channel with
# ffmpeg's ebur128 filter (ITU-R BS.1770: K-weighting, 400 ms blocks, the -70
# LUFS absolute and -10 LU relative gates). The integrated value covers the
# whole session, so the gain a player derives from it settles within the first
# minutes and then holds, keeping the programme's own dynamics. The result goes
# to loudness.json next to the manifest, rewritten about once a second.
#
# W only, on purpose: it is the one channel every decoder reproduces the same
# way, and the player knows its own decoder, so the player adds the offset from
# W to what its headphone render actually sounds like (measured per order on
# recorded material). Nothing here renders anything.
#
# Runs alongside the transcode, never inside it: a fault here cannot stop the
# stream. It reads finished segments only (a segment counts once the next one
# exists), so it runs one segment behind the live edge, which does not matter
# for an integrated value. A new session is noticed by the init segment being
# rewritten, or under PACKAGER=gpac by a newer run's init segment appearing
# (each encoder run prefixes its files: run0003-init-stream1.mp4,
# run0003-chunk-stream1-00007.m4s), and the measurement then starts again from
# nothing.
set -u
PATH=/usr/local/bin:/usr/bin:/bin${PATH:+:$PATH}
export PATH
dir=${LOUDNESS_DIR:-/opt/data/dash}
out=$dir/loudness.json
log=${LOUDNESS_LOG:-/tmp/nginx_rtmp_ffmpeg_log}

# seconds since the epoch; busybox and GNU stat, then BSD stat (the test on a Mac)
mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }

# the newest programme init segment: ffmpeg's init-stream1.m4s (or .webm), or
# the latest run's runNNNN-init-stream1.mp4 under PACKAGER=gpac
newest_init() { ls -t "$dir"/*init-stream1.* 2>/dev/null | grep -v '\.tmp$' | head -n 1; }

# Writes the session's programme segments to stdout in order: the init segment,
# then every finished chunk. Returns when the session changes.
feed() {
    init=$1 since=$2
    run=${init##*/}; run=${run%%init-stream1.*}
    # chunks share the init segment's extension, except GPAC's .mp4 init
    # segment, whose chunks are .m4s
    ext=${init##*.}
    [ "$ext" = mp4 ] && ext=m4s
    cat "$init" || return 0
    # the oldest chunk of this session still on disk (1 unless the meter
    # started late, or fell behind the muxer's window)
    first=$(ls "$dir/$run"chunk-stream1-*."$ext" 2>/dev/null | head -n 1)
    n=1
    if [ -n "$first" ] && [ "$(mtime "$first")" -ge "$since" ]; then
        n=${first##*-}; n=${n%.*}
        n=$(expr "$n" + 0)
    fi
    while :; do
        [ "$(mtime "$init")" = "$since" ] || return 0
        [ "$(newest_init)" = "$init" ] || return 0
        cur=$dir/${run}chunk-stream1-$(printf %05d "$n").$ext
        next=$dir/${run}chunk-stream1-$(printf %05d $((n + 1))).$ext
        t_cur=$(mtime "$cur") t_next=$(mtime "$next")
        if [ -n "$t_next" ] && [ "$t_next" -ge "$since" ] && [ -n "$t_cur" ] && [ "$t_cur" -ge "$since" ]; then
            cat "$cur" 2>/dev/null || return 0
            n=$((n + 1))
        elif [ -z "$t_cur" ] && [ -n "$t_next" ] && [ "$t_next" -ge "$since" ]; then
            n=$((n + 1))    # gone from the window before it was read: skip it
        else
            sleep 1
        fi
    done
}

while :; do
    init=$(newest_init)
    if [ -z "$init" ]; then sleep 2; continue; fi
    since=$(mtime "$init")
    [ -n "$since" ] || { sleep 2; continue; }
    echo "[loudness] measuring the programme from $(date -u -d "@$since" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo "$since")" >> "$log"
    rm -f "$out"
    # pan by index: c0 is the first channel, W, whatever layout name the
    # decoder guesses for the stream
    feed "$init" "$since" \
    | ffmpeg -hide_banner -nostdin -nostats -i pipe:0 -map 0:a:0 \
        -af 'pan=mono|c0=c0,ebur128=framelog=info' -f null - 2>&1 \
    | awk -v out="$out" -v since="$since" '
        function num(key,   s) {
            if (!match($0, key " *-?[0-9.]+")) return ""
            s = substr($0, RSTART + length(key), RLENGTH - length(key))
            gsub(/ /, "", s)
            return s
        }
        # -70 LUFS and below is the gate, not a level: nothing measured yet
        function lv(v) { return (v == "" || v + 0 <= -70) ? "null" : v }
        /Parsed_ebur128.* t: / {
            t = num("t:"); m = num("M:"); s = num("S:"); i = num("I:"); r = num("LRA:")
            if (++k % 10) next
            srand(); now = srand()
            tmp = out ".tmp"
            printf "{\"w_lufs\":%s,\"w_short_lufs\":%s,\"w_momentary_lufs\":%s,\"lra_lu\":%s,\"measured_s\":%.1f,\"session_start\":%d,\"updated\":%d}\n", \
                lv(i), lv(s), lv(m), (r == "" ? "null" : r), t, since, now > tmp
            close(tmp)
            system("mv -f \"" tmp "\" \"" out "\"")
        }'
    sleep 1
done
