FROM alpine:latest

# Download the required software (restic from the Alpine community repo, matches the target architecture)
RUN apk add --no-cache curl jq openssh-client tzdata bash restic

# COPY restic wrapper script
COPY restic /usr/local/bin
COPY docker-backup.sh /bin
CMD ["/bin/docker-backup.sh"]
# Uncomment in place of above CMD for test run
#CMD ["/bin/docker-backup.sh", "run-once"]

# Uncomment in place of above CMD for debugging
#COPY dummy.sh /bin
#CMD [ "/bin/dummy.sh" ]
