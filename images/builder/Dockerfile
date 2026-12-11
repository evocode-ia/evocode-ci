# BuildKit rootless com curl e jq: o pré-voo de credencial do Docker Hub e a
# atualização da descrição do repositório precisam dos dois, e a imagem
# oficial não traz. Roda sem daemon e sem privileged (o runner da casa é
# docker com privileged=false).
ARG BUILDKIT_VERSION=v0.35.1
FROM moby/buildkit:${BUILDKIT_VERSION}-rootless
USER root
RUN apk add --no-cache curl jq bash git gettext
USER 1000:1000
