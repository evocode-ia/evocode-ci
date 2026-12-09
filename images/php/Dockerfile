# Imagem de CI dos projetos Laravel: PHP + Composer + Node + as extensões que
# as suítes da casa usam. Existe para o job não gastar minuto instalando PHP a
# cada execução (o `setup-php` do Actions fazia isso em todo job).
#
# Usuário `ci` (uid 1000): o componente roda a suíte com ele, como o runner do
# Actions (não root). Teste que confere permissão de arquivo não passa como
# root, porque root ignora o chmod.
#
# pcov vem instalado e DESLIGADO (pcov.enabled=0): ligado sem ninguém medir
# cobertura, ele instrumenta a suíte à toa. O componente `laravel-ci` liga
# quando `coverage: true`. Xdebug não entra, pelos motivos do laravel-ci.
ARG PHP_VERSION=8.5
ARG NODE_VERSION=26
FROM node:${NODE_VERSION}-bookworm-slim AS node

FROM php:${PHP_VERSION}-cli-bookworm
ARG EXTENSOES="bcmath exif gd intl pcntl pdo_mysql pdo_pgsql redis sockets zip pcov @composer"

COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
COPY --from=mlocati/php-extension-installer:2.13.4 /usr/bin/install-php-extensions /usr/local/bin/

RUN set -eux; \
    ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm; \
    ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx; \
    apt-get update; \
    apt-get install -y --no-install-recommends git unzip ca-certificates curl jq; \
    install-php-extensions ${EXTENSOES}; \
    echo "pcov.enabled=0" > /usr/local/etc/php/conf.d/zz-pcov.ini; \
    echo "memory_limit=-1" > /usr/local/etc/php/conf.d/zz-ci.ini; \
    rm -rf /var/lib/apt/lists/*; \
    useradd --create-home --uid 1000 --shell /bin/bash ci; \
    php -v; composer --version; node --version; npm --version

ENV COMPOSER_ALLOW_SUPERUSER=1 \
    COMPOSER_NO_INTERACTION=1
