#!/bin/bash
# Checks that no publish token is in the logs of nginx-rtmp: not in the
# container log, and not in a log file inside the container. It also checks that
# the address of a redirect is on /stat without its token. Run it from the
# repository root after the tester has finished (docker compose up).
set -euo pipefail

logs=$(mktemp -d)
containers=""
cleanup() {
  # the copied logs first: they may hold a token
  rm -rf "$logs"
  for container in $containers; do docker rm -f "$container" > /dev/null; done
}
trap cleanup EXIT

# A failed copy ends the script, so a log that was not read never passes.
collect_logs() {
  docker logs "$1" > "$logs/$2.log" 2>&1
  docker cp "$1:/usr/local/nginx/logs" "$logs/$2-files" > /dev/null
}

wait_for_nginx() {
  for _ in $(seq 60); do
    if docker exec "$1" wget -q -O /dev/null http://127.0.0.1:80/ 2> /dev/null; then return; fi
    sleep 1
  done
  echo "nginx-rtmp did not start"
  exit 1
}

# redirect_to <address>: the next publish callback gets a redirect to it
redirect_to() {
  docker exec -d -e address="$1" "$failing" sh -c 'printf "HTTP/1.1 302 Found\r\nLocation: %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" "$address" | nc -l -p 9'
  if ! docker exec "$failing" timeout 20 sh -c 'until netstat -ltn | grep -q ":9 "; do sleep 0.2; done'; then
    echo "The test authentication service did not start"
    exit 1
  fi
}

# publish <stream name> <seconds>
publish() {
  docker exec "$failing" timeout 60 ffmpeg -v error -re -f lavfi -i testsrc2=size=320x180:rate=25 -t "$2" \
    -c:v libx264 -g 25 -f flv "rtmp://127.0.0.1:1935/live/$1?token=thisWillFail" || true
}

# expect <file> <status> <what it means>
expect() {
  if ! grep -Eq "\"GET /route_to_auth HTTP/[0-9.]+\" $2 " "$logs/$1"; then
    echo "No publish callback with status $2 ($3) in the container log"
    exit 1
  fi
}

# 1. The tester's own publishes: some with the right token, and one with the
# token "thisWillFail". The right one must be the test token of the workflows:
# it is used in commands below, where a real token could be seen.
tested=$(docker compose ps -aq nginx-rtmp)
token=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$tested" | sed -n 's/^RTMP_AUTH_TOKEN=//p')
if [ "$token" != thisWillPass ]; then
  echo "Run the tester with RTMP_AUTH_TOKEN=thisWillPass for this check"
  exit 1
fi
collect_logs "$tested" tester
expect tester.log 201 "right token"
expect tester.log 401 "wrong token"

# 2. The callbacks that nginx itself fails. Nothing listens at this
# authentication URL, and the last requests come faster than limit_req allows
# for one sender (addr, which nginx-rtmp adds to the callback).
failing=$(docker compose run -d -e RTMP_AUTH_URL=http://127.0.0.1:9/auth nginx-rtmp)
containers="$failing"
wait_for_nginx "$failing"
docker exec "$failing" sh -c 'for i in 1 2 3 4 5 6 7 8; do
  wget -q -O /dev/null "http://127.0.0.1:80/route_to_auth?name=stream1&addr=192.0.2.1&token=thisWillFail" 2> /dev/null
done; true'

# 3. An authentication service that redirects the publish to another server,
# with a token in the address. First nothing listens there. Then it is a second
# nginx-rtmp, which must get the application, the stream name and the token. It
# always uses the built-in authentication, which answers 201 to this token only.
redirect_to "rtmp://127.0.0.1:1936/live/copy?token=thisWillFail"
publish stream2 2

receiver=$(docker compose run -d -e RTMP_AUTH_URL=http://127.0.0.1:80/auth -e RTMP_AUTH_TOKEN="$token" nginx-rtmp)
containers="$containers $receiver"
wait_for_nginx "$receiver"
receiver_ip=$(docker exec "$receiver" hostname -i)
redirect_to "rtmp://$receiver_ip:1935/live/copy?token=$token"
publish stream3 10 &
received=no
for _ in $(seq 20); do
  stat=$(docker exec "$receiver" wget -q -O - http://127.0.0.1:80/stat | tr -d '\r\n')
  case $stat in
    *'<name>live</name><live><stream><name>copy</name>'*) received=yes; break ;;
  esac
  sleep 0.5
done
# The sender shows the address of the other server on its own /stat. This copy
# is searched for the tokens below, together with the logs.
docker exec "$failing" wget -q -O - http://127.0.0.1:80/stat > "$logs/failing-stat.xml"
wait
collect_logs "$receiver" receiver
if [ "$received" = no ]; then
  echo "The redirected stream did not reach the other server"
  exit 1
fi
expect receiver.log 201 "the token from the redirect"
if ! grep -qF "<address>$receiver_ip:1935</address>" "$logs/failing-stat.xml"; then
  echo "The address of the other server is not on /stat"
  exit 1
fi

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
  0) echo "A publish token reached the files above"; exit 1 ;;
  1) echo "No publish token in the logs or on /stat" ;;
  *) echo "The logs could not be searched"; exit 1 ;;
esac
