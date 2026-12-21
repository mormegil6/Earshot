#!/bin/sh
# Ends the show (see "Ending a show" in dash-package.sh). Telemetry runs it in
# this container as the nginx user: without arguments when a sender stops on
# purpose, with --mark just before a new source takes over. The packager
# settings come from packager.env and the manifest's address from the last
# run's state, so it needs no environment.
. /usr/local/bin/dash-package.sh
if [ "$1" = --mark ]; then
    [ "$PACKAGER" = gpac ] || exit 0
    dash_request_end >/dev/null
    exit
fi
dash_end_show
