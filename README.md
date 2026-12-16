# Weight Tracker build server

Runs Weight Tracker in production with docker compose (or podman compose). The
app image is built on a build machine, copied to the server as a tar file, and
loaded there - the server never builds anything and never pulls the app image
from a registry.

```
Internet ──> Cloudflare ──tunnel──> cloudflared ──> nginx ──> app (binary + SQLite volume)
                                                     :80      :5171
LAN ──────────────────────────────────────────────> nginx
                                                  HTTP_PORT (8082)
```

| Service       | Image                                | Notes                                                        |
|---------------|--------------------------------------|--------------------------------------------------------------|
| `app`         | `localhost/weight-tracker:<commit>`  | Loaded from a tar. Serves the API and the embedded Angular app on port 5171, which isn't published. Creates and migrates its SQLite database on startup. Read-only root filesystem, data only in the `weight-data` volume, no capabilities. Reachable only from nginx. |
| `nginx`       | `nginx:stable-alpine`                | Reverse proxy to the app. The only published port: `HTTP_PORT` (8082) on the LAN, and `:80` for the tunnel. Config in `nginx/default.conf`. |
| `cloudflared` | `cloudflare/cloudflared:latest`      | Only started when `TUNNEL_TOKEN` is set in `.env`.           |

There is no separate database service: the data is one SQLite file
(`/data/weight_tracker.db`) in the `weight-data` volume.

Run `make help` for every target.

## Files

| Path                 | Purpose                                                            |
|----------------------|--------------------------------------------------------------------|
| `docker-compose.yml` | The stack.                                                         |
| `nginx/default.conf` | Reverse proxy config.                                              |
| `Makefile`           | Build-machine and server targets.                                  |
| `.env.example`       | Template for `.env` (settings, server only).                       |
| `images/`            | Server only: image tars waiting to be released.                    |
| `dist/`              | Build machine only: image tars produced by `make image-save`.      |
| `backups/`           | Data volume archives from `make db-backup`.                        |

`.env`, `images/`, `dist/` and `backups/` are gitignored.

## Requirements

- **Build machine:** podman (or docker), git, make, ssh/scp for `upload`,
  `sync` and `deploy`. The app repo must be checked out at
  `../weight-tracker-rs` (override with `APP_DIR=...`). Node and Rust are not
  needed: the app's `Dockerfile` builds both.
- **Server:** docker with the compose plugin (`docker compose`), make, and ssh
  access from the build machine if you use `upload`/`sync`/`deploy`. The ssh
  user must be able to run docker without sudo (be in the `docker` group).

The Makefile uses podman if it's installed and docker otherwise. To force one,
pass e.g. `DOCKER=docker DOCKER_COMPOSE="docker compose"`.

## First-time server setup

1. From the build machine, copy the compose and Makefile files over:

   ```sh
   make sync SERVER=user@host        # copies to ~/weight-tracker on the server
   ```

2. On the server, create `.env` and set it up:

   ```sh
   cd ~/weight-tracker
   make env
   ```

3. Edit `.env`:
   - `VAPID_SUBJECT` - a `mailto:` address (or URL) for browser push
     notifications. Required; the stack won't start without it.
   - `TUNNEL_TOKEN` - from Cloudflare Zero Trust → Networks → Tunnels, if you
     want public access. Point the tunnel's public hostname at
     `http://nginx:80` (not `localhost`; cloudflared runs in its own container).
   - `GEMINI_API_KEY` - only if you want the generated routines.
   - `HTTP_PORT` if 8082 clashes with something.

4. Do a first release (below). `IMAGE_TAG` in `.env` starts empty, so the
   stack can't start until an image has been released.

## Release workflow

### Shortcut: everything from the build machine

```sh
make deploy SERVER=user@host      # build, save, upload, sync, then release on the server
```

The steps below do the same thing by hand.

### 1. Build the image (build machine)

```sh
make build        # builds localhost/weight-tracker:<commit> from the app's Dockerfile
make image-save   # writes dist/weight-tracker-<commit>.tar.gz
```

The tag is the app repo's commit (first 12 characters). If the app repo has
uncommitted changes, the tag gets a `-dirty` suffix so you can tell the build
doesn't match a commit exactly. The image is built for `linux/amd64`; pass
`PLATFORM=linux/arm64` for an ARM server.

### 2. Get the tar onto the server

Either copy it yourself into `~/weight-tracker/images/` on the server, or:

```sh
make upload SERVER=user@host
```

### 3. Release it (server)

```sh
cd ~/weight-tracker
make release                                        # newest tar in images/
make release FILE=images/weight-tracker-<commit>.tar.gz   # or a specific one
```

`make release` loads the tar, writes `IMAGE_TAG=<commit>` to `.env`, recreates
the app container from the new image, and waits up to `HEALTH_TIMEOUT` seconds
(default 60) for `/api/v1/health` to answer. It then starts nginx if needed and
reloads it, so nginx finds the new app container. The new version runs its
database migrations on startup. If it never becomes healthy, the command fails
and `make logs-app` shows why. To roll back, release an older tar with `FILE=`.

After changing `nginx/default.conf`, copy it over with `make sync` and run
`make nginx-reload`.

## Day-to-day

| Command | What it does |
|---|---|
| `make ps` | Service status. |
| `make logs-app` | Tail the app logs. |
| `make restart` | Restart all services. |
| `make down` / `make up` | Stop and start the stack (data is kept). |
| `make db-backup` | Archive the data volume to `backups/weight-data-<timestamp>.tar.gz`. Stops the app for a moment. |
| `make db-restore FILE=backups/<archive>.tar.gz` | Replace the database with an archive. Overwrites current data. |
| `make clean` | Stop everything and **delete all data**. Asks first. |

**Back up before you release a new version** if you care about the data.
Migrations run automatically on startup and aren't reversible from the app.

## Notes

- The database and the push signing key (the VAPID key is generated on first
  use and stored in the database) both live in the volume. Changing the VAPID
  key breaks every existing push subscription, so keep the volume.
- The app listens on port 5171 inside its container and isn't published. The
  only host port is `HTTP_PORT`, which nginx listens on.
