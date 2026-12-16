# Secret Station on Termux (ARM64, Rooted)

Self-contained container stack for running `secret-station` (Hugo + PaperMod +
Caddy + Comentario + `myxi-ntai` + PostgreSQL 18) on a rooted `aarch64` Android
phone under Termux.

Uses [`chroot-distro`](https://github.com/sabamdarif/chroot-distro) as the
container runtime (isolated behind `lib/runtime_cd.sh`), works on stock Android
kernels missing `CONFIG_USER_NS` / `CONFIG_IPC_NS` / `CONFIG_SYSVIPC`, and
defaults Caddy to port **`8080`** for local access or Cloudflare Tunnel.

## Quickstart

```sh
cd termux-arm64
cp .env.example .env
# Edit .env: set POSTGRES_PASSWORD, COMENTARIO_XSRF_SECRET, and BASE_URL

./manage.sh doctor
./manage.sh bootstrap
./manage.sh up
```

Site: `http://127.0.0.1:8080`  
Comentario admin: `http://127.0.0.1:8080/comentario/`  
ntai: `http://127.0.0.1:8080/ntai/`

## Port Layout (Shared Host Network)

Because all containers share Android's network namespace (`127.0.0.1`):

- **Caddy**: `HTTP_PORT=8080` (`CADDY_LISTEN=:8080`, or `127.0.0.1:8080` if only exposing via `cloudflared`)
- **Comentario**: `COMENTARIO_PORT=18080` (internal, proxied at `/comentario/*`)
- **ntai**: `NTAI_PORT=18081` (internal, proxied at `/ntai/*`)
- **PostgreSQL 18**: `POSTGRES_PORT=5432` (bound to `127.0.0.1` only)

## Common Commands

```sh
./manage.sh status        # Containers, running processes, port & HTTP checks
./manage.sh logs web -f   # Follow web logs (or `logs db -f`)
./manage.sh shell web     # Shell inside ss-web (or `shell db`)
./manage.sh site          # Fast Hugo rebuild & sync to /srv
./manage.sh rebuild       # Full Dockerfile rebuild + OCI export in _dist/
./manage.sh psql          # Connect to comentario DB
./manage.sh backup        # Create pg_dumpall tarball in ../backups/
./manage.sh restore FILE  # Restore a postgres-*.tar.gz dump
./manage.sh bundle        # Cache offline wheels, DB archive, and web OCI tarball
./manage.sh boot install  # Auto-start via Magisk /data/adb/service.d/
./manage.sh down          # Stop stack cleanly
```

## Notes

- **Cloudflare Tunnel**: Point `cloudflared` to `http://127.0.0.1:8080` and set
  `BASE_URL=https://myxi.eu.cc/comentario` in `termux-arm64/.env`. Optionally
  set `CADDY_LISTEN=127.0.0.1:8080` to keep Caddy off LAN/Wi-Fi interfaces.
- **Persistence**: `ss-db` holds PostgreSQL data, `termux-arm64/_data/web`
  holds Comentario's `/data`, and `manage.sh backup` produces tarballs
  interchangeable with root `just __restore`.
- **Reproducibility**: All versions and checksums are pinned in `versions.env`.
  Run `./manage.sh bundle` to save `chroot-distro` wheels (`_bundle/wheels/`),
  a base `ss-db` tarball (`_bundle/ss-db.tar.xz`), and the built OCI image
  (`_dist/secret-station-arm64.oci.tar.gz`) for offline rebuilds or importing
  into standard OCI runtimes.
