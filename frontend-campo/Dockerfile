FROM node:20-alpine AS build

WORKDIR /app

COPY package*.json ./
RUN npm ci

COPY . .
RUN npm run build

# Nginx sin privilegios (usuario 101, puerto 8080): si el contenedor se compromete, el proceso no es
# root (OWASP A05; ISO 27001 8.2). Por eso escucha en 8080 y no en 80.
# Se parte de la imagen oficial `nginx` (la misma del proxy), que recibe antes los parches que
# `nginx-unprivileged` (OWASP A06), y se adapta para correr sin root: sin la directiva `user`, con el PID
# en /tmp y la caché propiedad del usuario 101.
FROM nginx:1.30-alpine

RUN apk upgrade --no-cache \
    && sed -i -e '/^user /d' -e 's#^pid .*#pid /tmp/nginx.pid;#' /etc/nginx/nginx.conf \
    && chown -R 101:101 /var/cache/nginx
USER 101

COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=build /app/dist /usr/share/nginx/html

EXPOSE 8080

HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=5 \
    CMD wget -q -O /dev/null http://127.0.0.1:8080/ || exit 1
