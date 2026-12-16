# PgBouncer for Experiment 6. The PgBouncer project publishes no official
# image, and AGENTS.md rules out images from individual Docker Hub accounts, so
# this builds one from the official Alpine image and Alpine's own package.
# Both pinned; pgbouncer 1.26.1 is the upstream release current on 2026-12-16.
FROM alpine:3.25.1

RUN apk add --no-cache pgbouncer=1.26.1-r0

# Non-root numeric user, like the API (10001). PgBouncer needs no home or
# passwd entry; config comes from a ConfigMap, the user list is written at start.
USER 10002:10002
EXPOSE 6432
ENTRYPOINT ["pgbouncer"]
CMD ["/etc/pgbouncer-config/pgbouncer.ini"]
