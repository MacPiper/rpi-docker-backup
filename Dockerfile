FROM alpine:latest

# Download the required software (restic from the Alpine community repo, matches the target architecture;
# fuse for "restic mount")
RUN apk add --no-cache curl jq openssh-client tzdata bash restic fuse

# COPY restic wrapper script
COPY restic /usr/local/bin
COPY docker-backup.sh /bin
CMD ["/bin/docker-backup.sh"]
