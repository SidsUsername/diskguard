FROM alpine:3.20

RUN apk add --no-cache curl jq tzdata \
 && adduser -D -u 10001 diskguard \
 && mkdir /state \
 && chown diskguard /state

COPY diskguard.sh /usr/local/bin/diskguard
# strip Windows line endings if the script was edited on Windows, then make it executable
RUN sed -i 's/\r$//' /usr/local/bin/diskguard \
 && chmod 0755 /usr/local/bin/diskguard

ENV TZ=Etc/UTC \
    STATE_DIR=/state

# Remembers which torrents diskguard paused (so only those are resumed) and
# whether the low-space alert was already sent. Use a named volume, not a bind mount.
VOLUME /state

USER diskguard

HEALTHCHECK --interval=60s --timeout=5s --start-period=30s --retries=3 \
  CMD ["/usr/local/bin/diskguard", "health"]

ENTRYPOINT ["/usr/local/bin/diskguard"]
CMD ["run"]
