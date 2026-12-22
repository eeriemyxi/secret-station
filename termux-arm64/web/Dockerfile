# Build from the repository root context:
#   chroot-distro build -a arm64 -f termux-arm64/web/Dockerfile -t secret-station:termux-arm64 .
# Also compatible with standard Docker/Buildah/Podman (`docker build -f termux-arm64/web/Dockerfile .`).
#
# Every network-backed step uses a cache mount. chroot-distro keys a RUN on its
# parent layers plus the environment it can see, so one source edit downstream
# (or a different TERM) can miss a layer and would otherwise download apk/uv
# payloads again. Cache mounts live outside the image layers and survive those
# misses.

ARG ALPINE_VERSION=3.22
ARG HUGO_VERSION=0.169.0
ARG COMENTARIO_VERSION=3.19.0
ARG COMENTARIO_AMD64_SHA256=73af7c1f48057652318f2ffb3200b964f24fe5afc9ec24e8c40c2f0695787582
ARG COMENTARIO_ARM64_SHA256=a5f6bf08f00000f655adba97420ccdae4686e0ce665616ee43eb0c9b4a78e4ab
ARG PAPERMOD_COMMIT=118119693d8b5ac211b939775678310973bcb232
ARG UV_VERSION=0.13.17
ARG UV_AARCH64_MUSL_SHA256=3dbbf7b37a9d0af4522ac710a56b76217ee99679f4aded4b1ceb6f72ee37d825
ARG UV_X86_64_MUSL_SHA256=fc144c577172cbfa374cba6d7c5495007e9d176cc8eea57b028797e8cce817d5
ARG NTAI_VERSION=0.5.2

FROM alpine:${ALPINE_VERSION} AS site
# Pre-FROM args must be re-declared per stage or they expand to empty here.
ARG HUGO_VERSION
ARG PAPERMOD_COMMIT
ARG TARGETARCH
RUN --mount=type=cache,target=/var/cache/apk \
    apk update && apk add ca-certificates curl gcompat git libstdc++
RUN set -eu; \
    file="hugo_extended_${HUGO_VERSION}_linux-${TARGETARCH}.tar.gz"; \
    base="https://github.com/gohugoio/hugo/releases/download/v${HUGO_VERSION}"; \
    curl -fsSL --retry 3 -o /tmp/hugo.tgz "$base/$file"; \
    curl -fsSL --retry 3 -o /tmp/hugo.sums "$base/hugo_${HUGO_VERSION}_checksums.txt"; \
    expected=$(awk -v f="$file" '$2 == f { print $1 }' /tmp/hugo.sums); \
    [ "$expected" = "$(sha256sum /tmp/hugo.tgz | cut -d' ' -f1)" ] || { echo "hugo checksum mismatch" >&2; exit 1; }; \
    tar -xzf /tmp/hugo.tgz -C /usr/local/bin hugo; \
    rm /tmp/hugo.tgz /tmp/hugo.sums
WORKDIR /src
COPY . .
RUN rm -rf themes/PaperMod \
 && git init -q themes/PaperMod \
 && git -C themes/PaperMod remote add origin https://github.com/adityatelange/hugo-PaperMod.git \
 && git -C themes/PaperMod fetch -q --depth 1 origin "$PAPERMOD_COMMIT" \
 && git -C themes/PaperMod checkout -q FETCH_HEAD \
 && rm -rf themes/PaperMod/.git
RUN hugo --gc --minify --destination /srv


FROM alpine:${ALPINE_VERSION} AS runtime
ARG COMENTARIO_VERSION
ARG COMENTARIO_AMD64_SHA256
ARG COMENTARIO_ARM64_SHA256
ARG UV_VERSION
ARG UV_AARCH64_MUSL_SHA256
ARG UV_X86_64_MUSL_SHA256
ARG NTAI_VERSION
ARG TARGETARCH
RUN --mount=type=cache,target=/var/cache/apk \
    apk update && apk add ca-certificates caddy curl tini
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) sha=$COMENTARIO_AMD64_SHA256 ;; \
      arm64) sha=$COMENTARIO_ARM64_SHA256 ;; \
      *) echo "unsupported arch: $TARGETARCH" >&2; exit 1; \
    esac; \
    [ -n "$sha" ] || { echo "missing Comentario checksum for $TARGETARCH" >&2; exit 1; }; \
    url="https://gitlab.com/api/v4/projects/42486427/packages/generic/comentario/${COMENTARIO_VERSION}/comentario-static_${COMENTARIO_VERSION}_linux_${TARGETARCH}.tar.gz"; \
    curl -fsSL --retry 3 -o /tmp/comentario.tgz "$url"; \
    echo "${sha}  /tmp/comentario.tgz" | sha256sum -c -; \
    mkdir -p /opt/comentario; \
    tar -xzf /tmp/comentario.tgz -C /opt/comentario --strip-components=1; \
    rm /tmp/comentario.tgz

# Alpine 3.22's uv (0.7.22) lacks linux-aarch64-musl Python builds, which
# myxi-ntai>=0.5.2 requires (>=3.13); install the pinned musl release of uv.
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) uv_arch=x86_64-unknown-linux-musl; uv_sha=$UV_X86_64_MUSL_SHA256 ;; \
      arm64) uv_arch=aarch64-unknown-linux-musl; uv_sha=$UV_AARCH64_MUSL_SHA256 ;; \
      *) echo "unsupported arch: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    [ -n "$uv_sha" ] || { echo "missing uv checksum for $TARGETARCH" >&2; exit 1; }; \
    uv_url="https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-${uv_arch}.tar.gz"; \
    curl -fsSL --retry 3 -o /tmp/uv.tgz "$uv_url"; \
    echo "${uv_sha}  /tmp/uv.tgz" | sha256sum -c -; \
    tar -xzf /tmp/uv.tgz -C /usr/local/bin --strip-components=1 "uv-${uv_arch}/uv"; \
    rm /tmp/uv.tgz

RUN --mount=type=cache,target=/root/.cache/uv \
    uv python install 3.13 && \
    uv tool install --python 3.13 "myxi-ntai==${NTAI_VERSION}"

COPY --from=site /srv /srv
COPY termux-arm64/web/Caddyfile.tmpl /etc/caddy/Caddyfile.tmpl
COPY termux-arm64/web/secrets.yaml.tmpl /etc/comentario/secrets.yaml.tmpl
COPY termux-arm64/web/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

ENV STATIC_PATH=/opt/comentario/frontend \
    HOME=/root \
    PATH="/root/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    HOST=127.0.0.1 \
    PORT=18080 \
    COMENTARIO_PORT=18080 \
    NTAI_PORT=18081 \
    HTTP_PORT=8080 \
    CADDY_LISTEN=:8080 \
    POSTGRES_USER=postgres \
    POSTGRES_DB=comentario \
    POSTGRES_HOST=127.0.0.1 \
    POSTGRES_PORT=5432 \
    XDG_DATA_HOME=/data \
    XDG_CONFIG_HOME=/data/config
EXPOSE 8080
VOLUME ["/data"]
ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/entrypoint.sh"]
