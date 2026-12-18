# Zero-Cost Self-Hosted Homelab

Server Ubuntu LTS headless (~5 GB RAM / ~30 GB disk kosong) dengan **Tailscale Funnel `:443` + Serve `:8443`**, **Caddy host**, **Docker Compose**, **Python 3 admin wrapper** (`127.0.0.1:4002`), dashboard admin statis di `/admin/`, dan **PostgreSQL 16 shared opsional** untuk app multi-container. Semua perubahan dibuat dan divalidasi di device dev terpisah, lalu dikirim lewat SSH/tailnet.

Spesifikasi lengkap ada di `PROJECT.md`; kontrak kerja agent ada di `AGENTS.md`; playbook operasional ada di `.opencode/skills/HOMELAB_OPS.md`.

## Arsitektur Jalur

| Jalur | Publik / Privat | Alur |
| --- | --- | --- |
| Publik (`:443`) | Tailscale Funnel | Funnel `:443` → Caddy `127.0.0.1:8080` → `proxy/conf.d/public/*.caddy` → container app (`127.0.0.1:30xx`) |
| Privat (`:8443`) | Tailscale Serve + tailnet | Serve `:8443` → Caddy `127.0.0.1:8081` → `/admin/` (file statis) dan `/admin/api/*` → wrapper `127.0.0.1:4002` → `docker-admin.sh` / `sysinfo.sh` / `deploy-app.sh` / `database-admin.sh` |
| Database internal | Docker network `homelab-db` (`internal: true`) | App container → `homelab-postgres:5432`; tidak ada port yang dipublikasikan ke host |
| Kernel / Dev | Tailnet `tailscale0` | SSH key-only ke `:22` untuk shell, sysctl, eBPF, modul kernel |

* Tidak ada container web server terpisah untuk dashboard: `web/admin/` disajikan langsung oleh Caddy.
* Caddy berjalan dengan `admin off` (tanpa admin API); perubahan rute diterapkan lewat `caddy validate` lalu `systemctl restart caddy`.
* Semua port aplikasi & wrapper hanya bind ke `127.0.0.1`; `ufw` tidak membuka `8080`, `8081`, `4002`, port app, atau port database.
* Prefix API admin hanya `/admin/api/*` (Caddy melepas prefix sebelum meneruskan ke wrapper).

## Database: SQLite WAL vs Shared PostgreSQL

Setiap app dipilih salah satu lewat `DB_MODE` di `apps/<name>/.env`:

| Mode | Penyimpanan | Kapan dipakai |
| --- | --- | --- |
| `sqlite` (default) | `/data/app.db` di dalam volume app (`data/apps/<name>`) dengan `journal_mode=WAL`, `synchronous=NORMAL`, `busy_timeout=5000` | App tunggal/sederhana; hemat RAM |
| `postgres` | Container `homelab-postgres` (`postgres:16-bookworm`), database & role `app_<name>` | App yang butuh DB penuh atau berbagi engine dengan app lain |

Aturan keamanan PostgreSQL:

* Satu container internal `homelab-postgres` di network `homelab-db` (`internal: true`), **tanpa `ports:`**, `mem_limit 384m`, `cpus 0.50`, `shm_size 64m`, healthcheck `pg_isready`, data di `/opt/homelab/data/postgres`.
* Superuser admin `homelab_admin` hanya dipakai root/wrapper admin lewat `scripts/database-admin.sh`; password acak 64 hex disimpan di `config/database/postgres.env` (mode `600`, tidak di-commit/di-push).
* Setiap app mendapat role dan database bernama sama `app_<name>`: `LOGIN CREATEDB`, `CONNECTION LIMIT 20`, `NOSUPERUSER NOCREATEROLE NOREPLICATION NOBYPASSRLS`.
* `PUBLIC` di-revoke `CONNECT/TEMPORARY` pada database app; schema `public` dimiliki app role dan tidak dapat diakses role app lain. Admin/root tetap punya akses.
* Nama app maksimal **58 karakter** agar `app_<name>` tetap ≤ 63 byte.
* Password app disimpan di `apps/<name>/.env` (mode `600`), tidak pernah dicetak, di-log, atau dikembalikan dalam JSON. Rotasi lewat `database-admin.sh rotate <app>` atau tombol **Rotate password** di dashboard.
* App container mencapai database lewat hostname Docker `homelab-postgres:5432`. Environment app: `DB_MODE`, `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `DB_PASSWORD`, `DB_SSLMODE`, `SQLITE_PATH`, `SQLITE_JOURNAL_MODE`, `SQLITE_SYNCHRONOUS`, `SQLITE_BUSY_TIMEOUT_MS`.
* Helper stdlib di `apps/<name>/db.py` menyediakan koneksi SQLite WAL dan PostgreSQL (driver `psycopg`/`psycopg2` perlu ada di image app untuk mode postgres).

## Struktur Repositori

```text
.
├── setup.sh                      # Bootstrap CLI interaktif / --step / --all / --dry-run
├── setup/00-preflight.sh … 09-verify-setup.sh
├── tests/verify_setup.py         # Verifikasi one-shot di server (step 09)
├── lib/common.sh                 # Logging, dry-run, backup_file, audit_log, JSON helper
├── config/
│   ├── homelab.env.example       # Budget RAM/disk, port, SERVER_HOST/USER
│   ├── admin-wrapper.env.example # Token wrapper (jangan di-commit)
│   ├── database/postgres.env.example # Env admin PostgreSQL (jangan di-commit)
│   ├── Caddyfile.tmpl, daemon.json
│   ├── systemd/                  # Unit wrapper + timer cleanup/backup
│   └── sudoers.d/homelab-admin-wrapper
├── database/postgres/            # Compose shared PostgreSQL 16 (internal, tanpa ports)
├── proxy/conf.d/{public,private}/# Drop-in Caddy per app; private/admin-api.caddy
├── scripts/
│   ├── docker-admin.sh           # status, images, containers, limits, create, audit (--json)
│   ├── database-admin.sh         # status, ensure, rotate, selftest (--json)
│   ├── sysinfo.sh                # Inspeksi host/kernel (--json)
│   ├── deploy-app.sh             # Policy gate + ensure DB + deploy + rollback route Caddy
│   ├── tailscale-routes.sh       # Funnel :443 & Serve :8443
│   ├── cleanup-disk.sh           # Prune aman (tanpa volume data)
│   └── backup-config.sh          # Arsip config + snapshot SQLite + dump PostgreSQL, retensi 5
├── admin/wrapper/                # Python 3 stdlib HTTP wrapper + unit test
├── web/admin/                    # Dashboard statis (index.html, style.css, app.js)
├── apps/app-template/            # Template aman (127.0.0.1, limits, healthcheck, db.py)
├── apps/smoke-test/              # App uji ringan 64 MB
├── kernel-services/              # Artefak/daemon kernel (di server)
├── data/                         # Data persisten + admin-audit.log (tidak di-push)
├── backups/                      # Backup server & hasil pull (tidak di-push)
└── dev/
    ├── validate-local.sh         # Validasi lokal (Bash 3.2+, macOS/Linux/WSL)
    ├── push-to-server.sh         # rsync ke /opt/homelab + opsi --run setup
    └── pull-backup.sh            # Tarik arsip config-*.tar.gz
```

## Alur Kerja Device Dev

```bash
# 1. Siapkan konfigurasi dev (sekali saja; file ini tidak di-commit)
cp config/homelab.env.example config/homelab.env
# isi SERVER_HOST, SERVER_USER (dan sesuaikan budget/port jika perlu)

# 2. Validasi lokal
./dev/validate-local.sh

# 3. Simulasi lalu kirim
./dev/push-to-server.sh --dry-run
./dev/push-to-server.sh

# 4. Opsional: langsung jalankan langkah setup di server
./dev/push-to-server.sh --run --setup-args "--step 00"
```

`push-to-server.sh` tidak memakai `--delete` dan mengecualikan `data/`, `backups/`, `config/homelab.env`, `config/admin-wrapper.env`, `config/database/postgres.env`, `apps/*/.env`, `.opencode/node_modules/`, serta cache Python. Route Caddy yang dihasilkan di server dan volume data tidak tersentuh.

## Bootstrap Server (Anti-Lockout)

Jalankan di server sebagai user dengan sudo (SSH key sebaiknya sudah terpasang):

```bash
sudo ./setup.sh --step 00                      # preflight read-only
sudo ./setup.sh --step 01                      # dirs, journald, swap 2G, sysctl, unattended-upgrades
# pasang SSH key dari device dev (ssh-copy-id) sebelum lanjut
sudo ./setup.sh --step 02                      # Tailscale, OpenSSH hardening (lockout guard), UFW
sudo tailscale up                              # login bila belum; verifikasi SSH via IP tailscale
# setelah SSH via tailscale0 terbukti bekerja:
#   set KEEP_LAN_SSH_TEMP=false di config/homelab.env lalu jalankan ulang --step 02
sudo ./setup.sh --step 03,04,05,06,07          # Docker, Caddy, routes, timers, wrapper
sudo ./setup.sh --step 08                      # PostgreSQL shared, selftest, ensure app postgres
sudo ./setup.sh --step 09                      # verifikasi one-shot + E2E smoke-test
```

`--all` menjalankan `00` sampai `09` berurutan. Step `08` (`setup/08-database.sh`) membuat `config/database/postgres.env` sekali, menjalankan container `homelab-postgres`, menunggu `healthy`, menjalankan `database-admin.sh selftest`, lalu memastikan role/database untuk app existing yang memakai `DB_MODE=postgres`. Step `09` (`setup/09-verify-setup.sh`) menjalankan `tests/verify_setup.py` sekali di server: validasi statis + unit test wrapper, `caddy validate`, token mode 600, sudoers 4 script/unit, `app` policy, compose database (internal, tanpa ports), layanan & timer systemd, listener loopback `8080/8081/4002`, aturan UFW, hardening `sshd -T`, login `tailscale`/`tailscale0`, mapping Serve/Funnel, status + selftest PostgreSQL (role/database terisolasi), endpoint HTTP publik/privat, dashboard `/admin/`, auth API `401`/`200`, `sysinfo`, budget RAM, `/database/status`, deploy `smoke-test` (publik) + cek `/smoke-test/health` & `X-Forwarded-Prefix`/`X-Forwarded-For`, lalu kebijakan runtime semua container via `docker inspect`. `smoke-test` dibiarkan berjalan setelah tes. Lewati bagian E2E dengan `VERIFY_E2E=false` di `config/homelab.env` atau `--skip-e2e` (opsi `setup/09-verify-setup.sh --skip-e2e`).

`setup/02-ssh-ufw-tailscale.sh` hanya menonaktifkan `PasswordAuthentication` setelah `authorized_keys` ada **dan** `tailscale0` aktif. Jika belum, password auth dipertahankan dan peringatan dicetak.

## Konfigurasi & Rahasia

* `config/homelab.env` (server & dev, tidak di-commit): budget `RAM_APP_BUDGET_MB=2560`, `DISK_WARN_PCT=80`, `BACKUP_RETENTION=5`, `SWAP_SIZE_MB=2048`, port Tailscale/Caddy, `SERVER_HOST`/`SERVER_USER`, `KEEP_LAN_SSH_TEMP`, `ADD_USER_TO_DOCKER_GROUP=false`, `VERIFY_E2E=true`.
* `config/admin-wrapper.env` (server saja, mode `600`, tidak di-commit): dibuat otomatis oleh `setup/07-admin-wrapper.sh` dengan token acak 64 hex. Wrapper menolak start jika token kosong atau file dapat dibaca group/world. Jangan pernah commit file ini.
* `config/database/postgres.env` (server saja, mode `600`, tidak di-commit): dibuat otomatis oleh `setup/08-database.sh` dengan password admin acak 64 hex. Jangan pernah commit/push file ini.
* `apps/<name>/.env` (server saja, mode `600`, tidak di-commit): `TIER`, `APP_PORT`, `CONTAINER_PORT`, `IMAGE`, `MEM_LIMIT`, `CPU_LIMIT`, `DB_MODE`, `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `DB_PASSWORD`, `DB_SSLMODE`, `SQLITE_*`.
* `audit_log` menulis ke `data/admin-audit.log` dalam format JSON lines.

## Dashboard Admin & API Wrapper

URL privat (hanya dari perangkat di tailnet):

```text
https://<node>.<tailnet>.ts.net:8443/admin/
```

Masukkan token dari `/opt/homelab/config/admin-wrapper.env` (`ADMIN_WRAPPER_TOKEN=...`) pada kolom Unlock. Token disimpan hanya di `sessionStorage` tab tersebut atau memori; tombol Lock menghapusnya. Tidak ada CDN atau resource eksternal. Tab **Databases** menampilkan status PostgreSQL, mode DB tiap app, serta aksi **Use PostgreSQL / Re-sync** dan **Rotate password** (password tidak pernah ditampilkan).

Endpoint (semua butuh header `Authorization: Bearer <token>`, prefix `/admin/api` dilepas Caddy):

| Method | Path wrapper | Body | Aksi |
| --- | --- | --- | --- |
| GET | `/sysinfo` | – | Info host/kernel/layanan (JSON) |
| GET | `/docker/status` | – | Ringkasan RAM budget, disk, container, image |
| GET | `/docker/images` | – | Daftar image |
| POST | `/docker/images/pull` | `{"image":"nginx:alpine"}` | Pull image |
| DELETE | `/docker/images` | `{"image":"nginx:alpine","confirm":true}` | Hapus image (ditolak bila dipakai container) |
| POST | `/docker/images/prune` | `{"confirm":true}` | Prune dangling image (volume aman) |
| GET | `/docker/containers` | – | Daftar container |
| POST | `/docker/containers/{name}/{start\|stop\|restart}` | – | Kontrol container |
| DELETE | `/docker/containers/{name}` | `{"confirm":true}` | Hapus container tanpa `-v` (volume tetap) |
| PATCH | `/docker/containers/{name}/limits` | `{"mem_limit":"256m","cpus":"0.50"}` | Update limit runtime + sinkron ke `apps/<name>/.env` |
| POST | `/docker/apps` | `{"app":"myapp","image":"nginx:alpine","port":3010,"container_port":80,"mem_limit":"256m","cpus":"0.50","tier":"public","db_mode":"sqlite","deploy":true}` | Scaffold app dari template aman (opsional deploy); `db_mode` `sqlite` atau `postgres` |
| GET | `/docker/audit?lines=50` | – | Tail audit log (1..500 baris) |
| GET | `/database/status` | – | Status container PostgreSQL, admin, role/database app |
| POST | `/database/ensure` | `{"app":"myapp"}` | Provision/re-sync role+database `app_myapp`, set `DB_MODE=postgres` |
| POST | `/database/rotate` | `{"app":"myapp","confirm":true}` | Rotasi password DB app (restart/redeploy app untuk menerapkan) |

Detail keamanan wrapper:

* Hanya Python 3 standard library, bind `127.0.0.1:4002`, body maksimum 64 KB, timeout subprocess 30 detik.
* Perintah dijalankan via `subprocess.run([...], shell=False)` dengan allowlist script dan validasi regex; `shell=True`/`os.system` dilarang dan dicek oleh `validate-local.sh`.
* Service berjalan sebagai user sistem `homelab-admin`; sudoers sempit hanya mengizinkan `docker-admin.sh`, `sysinfo.sh`, `deploy-app.sh`, dan `database-admin.sh` tanpa argumen bebas. Karena memakai `sudo`, unit systemd memakai `NoNewPrivileges=no` (terdokumentasi di unit), dengan `MemoryMax=128M`.
* Aksi destruktif wajib `{"confirm": true}`; wrapper menolak `0.0.0.0` dan mencatat setiap aksi ke audit log. Respons error tidak membocorkan internal.

## Perintah Operasional Umum

```bash
# Di server
sudo /opt/homelab/scripts/sysinfo.sh --json
sudo /opt/homelab/scripts/docker-admin.sh status --json
sudo /opt/homelab/scripts/docker-admin.sh images list --json
sudo /opt/homelab/scripts/docker-admin.sh containers list --json
sudo /opt/homelab/scripts/docker-admin.sh limits myapp 256m 0.50
sudo /opt/homelab/scripts/docker-admin.sh create myapp --image nginx:alpine --port 3010 --db-mode postgres
sudo /opt/homelab/scripts/docker-admin.sh audit 50
sudo /opt/homelab/scripts/deploy-app.sh check myapp
sudo /opt/homelab/scripts/deploy-app.sh deploy myapp --tier public
sudo /opt/homelab/scripts/database-admin.sh status --json
sudo /opt/homelab/scripts/database-admin.sh ensure myapp
sudo /opt/homelab/scripts/database-admin.sh rotate myapp
sudo /opt/homelab/scripts/database-admin.sh selftest
sudo /opt/homelab/scripts/tailscale-routes.sh status
sudo /opt/homelab/scripts/cleanup-disk.sh
sudo /opt/homelab/scripts/backup-config.sh

# Di device dev
./dev/pull-backup.sh --dry-run
./dev/pull-backup.sh

# Status layanan
sudo systemctl status homelab-admin-wrapper --no-pager
sudo systemctl status caddy --no-pager
```

## Aturan Keamanan & Batasan

* Dilarang `privileged: true`, mount `/var/run/docker.sock` ke container aplikasi, atau bind port selain `127.0.0.1:`.
* Aplikasi baru wajib `restart: unless-stopped`, `mem_limit`, `cpus`, dan `healthcheck`; budget total limit aplikasi ≤ `RAM_APP_BUDGET_MB` (2560 MB). PostgreSQL shared memakai 384 MB.
* Container PostgreSQL tidak boleh memiliki `ports:`, tetap di network `internal: true`, dan hanya dapat diakses app lewat `homelab-db`.
* Cleanup/remove tidak pernah menghapus volume di `/opt/homelab/data/` (tidak ada `docker rm -v`/`prune --volumes`). `database-admin.sh` tidak pernah drop database/role app.
* Jangan menonaktifkan `PasswordAuthentication` atau menutup SSH LAN sebelum SSH key dan koneksi `tailscale0` terverifikasi.
* Jangan commit/push `.env`, token wrapper, password PostgreSQL, authkey Tailscale, atau SSH key.
* Skrip `dev/` kompatibel Bash 3.2+; skrip `setup/` dan `scripts/` memakai `set -Eeuo pipefail`, mendukung `--dry-run`, idempoten, dan memakai `backup_file` sebelum menimpa file aktif.

## Validasi Lokal

`./dev/validate-local.sh` memeriksa: `bash -n` (dan `shellcheck -x -S error` bila tersedia), `python3 -m py_compile` (termasuk `tests/verify_setup.py` dan helper DB template), JSON `config/daemon.json`, YAML compose app + database (bila PyYAML ada), line ending LF, guardrail keamanan wrapper/app/PostgreSQL (tanpa ports/privileged/docker.sock), aset frontend tanpa URL eksternal, kecocokan DOM id `index.html` ↔ `app.js`, executable bit, smoke test JSON `sysinfo.sh`/`docker-admin.sh`/`database-admin.sh --dry-run`, dan unit test wrapper (`python3 -m unittest discover -s admin/wrapper/tests`).

## Verifikasi Setelah Setup

Verifikasi nyata dijalankan otomatis sekali oleh `setup/09-verify-setup.sh` (bagian dari `--all`). Output `[PASS]/[FAIL]/[SKIP]` dan ringkasan `PASS=… FAIL=… SKIP=…`; exit non-zero bila ada yang gagal (lalu perbaiki dan jalankan ulang `sudo ./setup.sh --step 09`). Tidak ada token yang dicetak. Pratinjau tanpa menyentuh server: `sudo ./setup.sh --dry-run --step 09`.
