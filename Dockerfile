# One wrapper image for both Hatchet services on Railway, built on Hatchet's own pinned
# release images. HATCHET_SERVICE picks the role: "dashboard" (API + web UI, the public
# domain) or "engine" (the gRPC server workers connect to). The wrapper adds what Railway
# needs: secrets generated once and kept in Postgres, migrations on start, the first admin
# created from variables with sign-up off, and a notice page instead of a crash loop.
FROM ghcr.io/hatchet-dev/hatchet/hatchet-engine:v0.121.5 AS engine
FROM ghcr.io/hatchet-dev/hatchet/hatchet-admin:v0.121.5 AS admin
FROM ghcr.io/hatchet-dev/hatchet/hatchet-migrate:v0.121.5 AS migrate
FROM ghcr.io/hatchet-dev/hatchet/hatchet-dashboard:v0.121.5

RUN apk add --no-cache postgresql-client
COPY --from=engine /hatchet/hatchet-engine /hatchet/hatchet-engine
COPY --from=admin /hatchet/hatchet-admin /hatchet/hatchet-admin
COPY --from=migrate /hatchet/hatchet-migrate /hatchet/hatchet-migrate
COPY --chmod=0755 railway-entrypoint.sh /hatchet/railway-entrypoint.sh

WORKDIR /hatchet
ENTRYPOINT ["/hatchet/railway-entrypoint.sh"]
CMD []
