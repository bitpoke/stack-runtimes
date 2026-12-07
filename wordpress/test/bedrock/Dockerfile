ARG BUILDER_IMAGE=ghcr.io/bitpoke/wordpress-runtime:bedrock-build
ARG RUNTIME_IMAGE=ghcr.io/bitpoke/wordpress-runtime:bedrock
FROM ${BUILDER_IMAGE} AS builder
FROM ${RUNTIME_IMAGE}
COPY --from=builder --chown=www-data:www-data /app /app
