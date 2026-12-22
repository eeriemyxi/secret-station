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
# BASE_URL must match the public URL (e.g. https://myxi.eu.cc/comentario); it is
# baked into /comentario/comentario.js. A localhost value breaks the embed on the
# public site (CORS errors against http://localhost:8080).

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
./manage.sh rebuild       # Rebuild ss-web from Dockerfile and reinstall
./manage.sh psql          # Connect to comentario DB
./manage.sh backup        # Create pg_dumpall tarball in ../backups/
./manage.sh restore FILE  # Restore a postgres-*.tar.gz dump
./manage.sh bundle        # Cache offline wheels, pristine DB seed, and web OCI tarball
./manage.sh cache         # Show (or prune) chroot-distro's build cache
./manage.sh boot install  # Auto-start via Magisk /data/adb/service.d/
./manage.sh down          # Stop stack cleanly
```

## Notes

- **Cloudflare Tunnel**: Point `cloudflared` to `http://127.0.0.1:8080` and set
  `BASE_URL=https://myxi.eu.cc/comentario` in `termux-arm64/.env`, then
  `./manage.sh restart`. Changing `BASE_URL` only takes effect after the web
  container restarts. Optionally set `CADDY_LISTEN=127.0.0.1:8080` to keep
  Caddy off LAN/Wi-Fi interfaces.
- **Web environment**: `manage.sh` renders the web tier's settings and secrets
  to `termux-arm64/_data/web/secret-station.env` (`0600`) on the `/data` bind,
  so web secrets stay off the web container command line. (`ss-db` still
  receives `POSTGRES_PASSWORD` via `chroot-distro -e`.)
- **Persistence**: `ss-db` holds PostgreSQL data, `termux-arm64/_data/web`
  holds Comentario's `/data` and the rendered config, and `../backups/` holds
  `manage.sh backup` tarballs interchangeable with root `just __restore`.
  `restore` imports over the local trust socket, then re-applies the `.env`
  password.
- **Database**: `ss-db` runs a hardened init script (no xtrace, scram host
  auth, included config rewritten on start, password re-sync) around the
  mmap-backed SysV shm shim (`db/sysv_shm_shim.c`); migrations own database
  creation. `bootstrap` refreshes the init script and recompiles the shim when
  its source hash changes.
- **Rebuild vs bundle**: `rebuild` builds the new image before swapping out the
  live `ss-web` (supports `--no-start`); `bundle` produces the offline artifacts.
  `bundle` builds a pristine `ss-db` seed (no cluster data) and skips the OCI
  export when the input hash is unchanged; existing wheel caches are reused.
- **Reproducibility**: All versions and checksums are pinned in `versions.env`.
  Run `./manage.sh bundle` to save `chroot-distro` wheels (`_bundle/wheels/`),
  a pristine `ss-db` tarball (`_bundle/ss-db.tar.xz`) plus manifest, and the
  built OCI image (`_dist/secret-station-arm64.oci.tar.gz`) for offline rebuilds
  or importing into standard OCI runtimes. Rebuilds keep dependency downloads in
  chroot-distro's build cache (see `./manage.sh cache`).
- **Isolation caveat**: without user namespaces the container's root has real
  host root capabilities (chroot-distro prints this on `login`). That is the
  documented behavior of this runtime on stock kernels, not something this
  stack can tighten.
