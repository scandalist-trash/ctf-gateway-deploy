FROM alpine:3.24.4

RUN apk add --no-cache iproute2 python3 wireguard-tools-wg

COPY keys.sh scoreboard.sh client.sh check.py /opt/board/
COPY scoreboard.json /opt/board/www/scoreboard.json
