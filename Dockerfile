# syntax=docker/dockerfile:1
# Expressir hosted validation service - reference container image
# (expressir#1098).
#
# Installs the published Expressir gem (with its precompiled Linux native
# core) and runs the HTTP JSON API from `expressir serve` under a
# non-root user. The hosted configuration is read from the YAML file at
# /etc/expressir/service.yml; mount one over it at run time (see
# deploy/service.example.yml and docs/_guides/cli/hosted-validation.adoc).
#
#   docker build -t expressir-validation .
#   docker run --rm -p 8080:8080 \
#     -e EXPRESSIR_TOKEN_DEMO=change-me \
#     -v "$PWD/deploy/service.example.yml:/etc/expressir/service.yml:ro" \
#     expressir-validation
#
# Pin EXPRESSIR_VERSION to a released gem version for reproducible
# deployments: --build-arg EXPRESSIR_VERSION=2.5.55.
FROM ruby:4.1-slim

ARG EXPRESSIR_VERSION=latest

RUN if [ "${EXPRESSIR_VERSION}" = "latest" ]; then \
      gem install expressir --no-document; \
    else \
      gem install expressir -v "${EXPRESSIR_VERSION}" --no-document; \
    fi \
 && groupadd --system expressir \
 && useradd --system --gid expressir --create-home \
      --home-dir /var/lib/expressir expressir \
 && install -d -m 0755 /etc/expressir

COPY deploy/service.example.yml /etc/expressir/service.example.yml

USER expressir
WORKDIR /var/lib/expressir
EXPOSE 8080

# Matches the default port in deploy/service.example.yml; override
# EXPRESSIR_PORT when the service listens on a different port.
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD ruby -rsocket -e 's = TCPSocket.new("127.0.0.1", Integer(ENV.fetch("EXPRESSIR_PORT", "8080"))); s.write("GET /v1/health HTTP/1.0\r\n\r\n"); status = s.gets.to_s; s.close; exit(status.include?(" 200 ") ? 0 : 1)'

ENTRYPOINT ["expressir", "serve"]
CMD ["--config", "/etc/expressir/service.yml"]
