# Plan: Reproducible ARM64 Termux Stack (`termux-arm64/`)

**Date:** 2026-12-17  
**Target host tested:** `r10` (`aarch64`, Android 17 / API 37, rooted via MagiskSU, stock kernel `4.19.325-cip135-st19-sashimi`, `SELinux: Enforcing`, `/data` on `f2fs` with `nosuid,nodev`)

---

## 1. Why This Architecture

### Kernel & Container Runtime Findings on `r10`
- **No `/dev/kvm`**: hardware VMs are unavailable.
- **Docker/Podman are not viable on stock kernel**:
  - Missing `CONFIG_USER_NS`, `CONFIG_IPC_NS`, `CONFIG_SYSVIPC`, `CONFIG_POSIX_MQUEUE`, `CONFIG_CGROUP_DEVICE`, `CONFIG_CGROUP_PIDS`, `CONFIG_NF_TABLES`, `CONFIG_NETFILTER_XT_MATCH_ADDRTYPE`.
  - Termux's existing `dockerd` crash-loops on `iptables ... -m addrtype --dst-type LOCAL -j DOCKER` and missing `/sys/fs/cgroup/devices`.
  - `podman` and `crun` are not packaged in Termux and hit the same `USER_NS` / `IPC_NS` / `CGROUP_DEVICE` / netfilter gaps.
- **`sabamdarif/chroot-distro` (`3.4.3`) fits cleanly**:
  - `chroot-distro info` confirms `CLONE_NEWNS`, `CLONE_NEWPID`, `CLONE_NEWUTS`, `CLONE_NEWCGROUP`, `newinstance` `devpts`, and `tmpfs` (`/dev`, `/dev/shm` 256M) all work on `r10`.
  - Only `CLONE_NEWNS` is mandatory in `chroot-distro`; missing `CLONE_NEWIPC` and `CLONE_NEWUSER` degrade cleanly to Tier C (`PR_CAPBSET_DROP` + mount/PID/UTS isolation).
  - `ensure_rootfs_exec` automatically creates a `suid,exec` self-bind over the `f2fs` `nosuid,nodev` `/data` partition.
  - `CD_SU_MOUNT_MASTER=1` passes `--target 0` to MagiskSU so mounts are shared consistently across SSH sessions, interactive Termux, and Magisk `service.d` boot scripts.

### Key Application & Kernel Constraints
1. **Host network sharing (`127.0.0.1`)**:
   - All containers share the phone's network namespace.
   - Caddy cannot bind `:8080` if Comentario is also on `:8080` (`PORT=8080` in `Dockerfile`), so on Termux Comentario moves to an internal port (`COMENTARIO_PORT=18080`) and `ntai` to `NTAI_PORT=18081`, leaving **Caddy on `HTTP_PORT=8080` (default)** for `http://127.0.0.1:8080` and Cloudflare Tunnel (`cloudflared`).
2. **PostgreSQL without `CONFIG_SYSVIPC`**:
   - Configure `shared_memory_type = mmap`, `dynamic_shared_memory_type = mmap`, and `listen_addresses = '127.0.0.1'`.
3. **Reproducibility beyond `chroot-distro`**:
   - Pin all component versions (`CHROOT_DISTRO_VERSION`, `ALPINE_VERSION`, `POSTGRES_IMAGE`, `HUGO_VERSION`, `COMENTARIO_VERSION`, `PAPERMOD_COMMIT`, `NTAI_VERSION=0.5.2`) in `termux-arm64/versions.env`.
   - Keep `termux-arm64/web/Dockerfile` as a standard OCI Dockerfile using the repo root as build context (matching `../Dockerfile` + `termux-arm64/web/` overlays).
   - Isolate all `chroot-distro` commands behind `termux-arm64/lib/runtime_cd.sh` so another chroot/OCI driver can replace it without changing `manage.sh` workflows.
   - Provide `manage.sh bundle` to cache Python wheels (`chroot-distro`, `backports.zstd`), `ss-db` rootfs/backup, and exported `secret-station` OCI/rootfs tarballs under `_bundle/` and `_dist/` for offline/zero-PyPI rebuilds.
   - Keep persistent state outside `ss-web` (`_data/web` bind-mounted to `/data`, `ss-db` holding Postgres, `.env` holding secrets) and keep `manage.sh backup` format identical to `just backup` (`tar.gz` containing `postgres.sql`).
4. **Isolation & Bind Mount Nuance in `chroot-distro`**:
   - `--isolated` suppresses custom `--bind` mounts in `chroot-distro` (`bindings.py`), whereas `CD_USE_NS=1` + `--minimal` preserves mount/PID/UTS namespaces *and* allows `--bind ./_data/web:/data`.
   - `ss-db` uses `--isolated` (needs no host binds); `ss-web` uses `CD_USE_NS=1` + `--minimal` + `--bind` for `_data/web:/data`.
5. **Upstream `docker/entrypoint.sh` fix**:
   - `termux-arm64/web/entrypoint.sh` traps `INT TERM` for all three PIDs (`comentario`, `caddy`, `ntai`) and parameterizes `POSTGRES_HOST`, `COMENTARIO_PORT`, `NTAI_PORT`, and `HTTP_PORT`.

---

## 2. Directory Layout

```text
termux-arm64/
├── README.md                  # Setup, ports, Cloudflare Tunnel, boot, troubleshooting
├── .env.example               # HTTP_PORT=8080, COMENTARIO_PORT=18080, NTAI_PORT=18081, BASE_URL, POSTGRES_PASSWORD
├── versions.env               # Pinned versions + SHA256s (ntai=0.5.2, Hugo=0.169.0, Comentario=3.19.0, chroot-distro=3.4.3)
├── manage.sh                  # High-level management script
├── lib/
│   ├── common.sh              # Logging, root/su helpers, .env loading, preflight checks
│   └── runtime_cd.sh          # Swappable chroot-distro adapter (CD_SU_MOUNT_MASTER=1)
├── db/
│   └── init-postgres.sh       # Idempotent PG18 initdb + mmap/loopback config + migrations
├── web/
│   ├── Dockerfile             # ARM64 Alpine image built from repo root context
│   ├── Caddyfile.tmpl         # Parameterized HTTP_PORT (default 8080), COMENTARIO_PORT (18080), NTAI_PORT (18081)
│   ├── secrets.yaml.tmpl      # Parameterized POSTGRES_HOST (127.0.0.1), POSTGRES_PASSWORD, XSRF_SECRET
│   └── entrypoint.sh          # Renders templates and supervises comentario + caddy + ntai
├── boot/
│   └── secret-station.sh      # Magisk /data/adb/service.d template for auto-start
├── _bundle/                   # (gitignored) Offline wheels + exported archives
├── _data/                     # (gitignored) Persistent web /data bind mount
└── _dist/                     # (gitignored) Exported OCI image / rootfs tarballs
```

---

## 3. High-Level `manage.sh` Commands

- `doctor` — Check Termux deps, Magisk `su --target 0`, Phantom Process Killer, crashing `dockerd`, port conflicts (`8080`, `5432`, `18080`, `18081`), `chroot-distro info`.
- `bootstrap` — Install/pin `chroot-distro` (from `_bundle/` or PyPI), disable Phantom Process Killer & crashing `dockerd`, pull/init `ss-db`, build/install `ss-web`, run migrations.
- `up` / `down` / `restart` — Ordered start/stop (`ss-db` → `pg_isready` → migrations → `ss-web` → HTTP healthchecks).
- `status` — Show container state, PIDs, listening sockets, and live HTTP checks.
- `logs [db|web] [-f]` — View or follow `run.log`.
- `shell [db|web]` — Enter container shell.
- `site` — Rebuild only Hugo static files and sync them into `ss-web:/srv` (or fast-rebuild `ss-web` if needed).
- `rebuild [--no-start]` — Rebuild `ss-web` image from `Dockerfile`, replace `ss-web`, keep DB & `_data/web`.
- `psql` — Open interactive `psql` in `ss-db`.
- `backup [dir]` / `restore <file>` — `just backup`/`just __restore`-compatible `postgres.sql` tarballs.
- `bundle` — Export offline wheels + pristine `ss-db` seed + `ss-web` OCI tarball to `_bundle/` & `_dist/`.
- `cache [status|prune [SIZE]]` — Inspect or prune chroot-distro's build cache.
- `reset` — Wipe DB cluster + `_data/web` cleanly and re-run `up`.
- `destroy [--purge-cache]` — Stop and remove `ss-db`, `ss-web`, and `_data/`.
- `boot [install|uninstall|status]` — Manage Magisk `/data/adb/service.d/secret-station.sh`.
