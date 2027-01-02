#!/bin/bash
# Checks that no publish token is in the logs of nginx-rtmp: not in the
# container log, and not in a log file inside the container. Run it from the
# repository root after the tester has finished (docker compose up).
set -euo pipefail

logs=$(mktemp -d)
failing=""
cleanup() {
  # the copied logs first: they may hold a token
  rm -rf "$logs"
  if [ -n "$failing" ]; then docker rm -f "$failing" > /dev/null; fi
}
trap cleanup EXIT

# A failed copy ends the script, so a log that was not read never passes.
collect_logs() {
  docker logs "$1" > "$logs/$2.log" 2>&1
  docker cp "$1:/usr/local/nginx/logs" "$logs/$2-files" > /dev/null
}

# expect <file> <status> <what it means>
expect() {
  if ! grep -Eq "\"GET /route_to_auth HTTP/[0-9.]+\" $2 " "$logs/$1"; then
    echo "No publish callback with status $2 ($3) in the container log"
    exit 1
  fi
}

# 1. The tester's own publishes: some with the right token, and one with the
# token "thisWillFail".
tested=$(docker compose ps -aq nginx-rtmp)
token=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$tested" | sed -n 's/^RTMP_AUTH_TOKEN=//p')
if [ -z "$token" ]; then
  echo "Set RTMP_AUTH_TOKEN: without it no publish sends a right token"
  exit 1
fi
collect_logs "$tested" tester
expect tester.log 201 "right token"
expect tester.log 401 "wrong token"

# 2. The callbacks that nginx itself fails. Nothing listens at this
# authentication URL, and the last requests come faster than limit_req allows
# for one sender (addr, which nginx-rtmp adds to the callback).
failing=$(docker compose run -d -e RTMP_AUTH_URL=http://127.0.0.1:9/auth nginx-rtmp)
for _ in $(seq 60); do
  if docker exec "$failing" wget -q -O /dev/null http://127.0.0.1:80/ 2> /dev/null; then break; fi
  sleep 1
done
docker exec "$failing" sh -c 'for i in 1 2 3 4 5 6 7 8; do
  wget -q -O /dev/null "http://127.0.0.1:80/route_to_auth?name=stream1&addr=192.0.2.1&token=thisWillFail" 2> /dev/null
done; true'

# 3. An authentication service that redirects the publish to another server,
# with a token in the address.
docker exec -d "$failing" sh -c 'while true; do
  printf "HTTP/1.1 302 Found\r\nLocation: rtmp://127.0.0.1:1936/live/copy?token=thisWillFail\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" | nc -l -p 9
done'
if ! docker exec "$failing" timeout 20 sh -c 'until netstat -ltn | grep -q ":9 "; do sleep 0.2; done'; then
  echo "The test authentication service did not start"
  exit 1
fi
docker exec "$failing" timeout 20 ffmpeg -v error -f lavfi -i testsrc2=size=320x180:rate=25 -t 2 \
  -c:v libx264 -g 25 -f flv "rtmp://127.0.0.1:1935/live/stream2?token=thisWillFail" || true
sleep 1
collect_logs "$failing" failing
expect failing.log 502 "authentication service does not answer"
expect failing.log 401 "refused by limit_req"
expect failing.log 302 "redirect to another server"
# The 302 above is nginx's line. This one is nginx-rtmp's, when it follows the
# redirect.
if ! grep -q "notify: push 'stream2' to '127.0.0.1:1936" "$logs/failing.log"; then
  echo "nginx-rtmp did not follow the redirect"
  exit 1
fi

# Only the names of the files: a matching line would print the token here.
found=0
grep -rlF -e thisWillFail -e "$token" "$logs" || found=$?
case $found in
  0) echo "A publish token reached the logs"; exit 1 ;;
  1) echo "No publish token in the logs" ;;
  *) echo "The logs could not be searched"; exit 1 ;;
esac
