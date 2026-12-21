# Agent images

- `agent-base` — Claude Code (native installer) plus the BEAM toolchain, built `FROM` a `hexpm/elixir` tag.
- `agent-orchestrator` — the base plus T3 Code (default), the Claude Remote Control fallback, and the `vagus` and `worker-config` helpers. Its `BASE` build arg is the base image ref.

Both are `linux/arm64` only and published to `ghcr.io/bbangert/vagus-agent-base` and `ghcr.io/bbangert/vagus-agent-orchestrator`. Boards only build thin per-task layers on top.

## Size

The budget is 2 GB. Measured: the base is 739 MB as docker reports it and 752 MB as podman reports it on the board; the T3 orchestrator measured 1.27 GB on the Rubik Pi 3.

## Publishing

Push a tag `images-vX.Y.Z` (publishes `X.Y.Z`, `sha-<short>` and `latest`), or run the `images` workflow manually with a `tag` input (publishes that tag and `sha-<short>`, never `latest`).

Publish the pinned orchestrator image before releasing firmware that uses it.
Run `scripts/device/agent-backends.sh IMAGE` on a Podman host with jq and
ARM64 support to exercise the default, fallback, SSH listener and state
persistence. Pass a second image argument to exercise an upgrade from that
release, for example `ghcr.io/bbangert/vagus-agent-orchestrator:0.4.0`.

## Bumping T3 Code

Update `T3_VERSION` and the corresponding Linux ARM64 archive digest
`T3_SHA256` in `agent-orchestrator/Containerfile` together. Test first
startup and reuse of a populated data directory.

## Claude Code version

Claude Code is not pinned. The build seeds whatever the native installer serves (`CLAUDE_CHANNEL=latest`) and the auto-updater stays on, so a running container updates itself and a new Claude needs no new image. Pass `--build-arg CLAUDE_CHANNEL=stable` or an exact version for a build that needs one.

## Python pins

`agent-base/requirements.txt` pins every Python dependency except `edlclient`. Regenerate it from a built image: `docker run --rm vagus-agent-base:<tag> /opt/venv/bin/pip freeze | grep -v '^edlclient'`.

## Bumping the BEAM

The `BEAM_IMAGE` build arg (a `hexpm/elixir` tag) must be the same OTP major as `OTP_VERSION` in `.github/workflows/release.yml`, because `vagus` speaks distribution to the board and that only needs the same major. The OTP patch release and the Elixir version are the image's own pins and need not track the firmware's; the image's OTP 29.2 ships erts 17.1.3.

## Local test builds

```sh
docker build --platform linux/arm64 -f images/agent-base/Containerfile -t agent-base images/agent-base   # needs QEMU/binfmt
docker build --platform linux/arm64 -f images/agent-orchestrator/Containerfile --build-arg BASE=agent-base -t agent-orchestrator images/agent-orchestrator

# directly on a board
podman build --network=host --platform linux/arm64 -t agent-base images/agent-base
```

## Pulling on a board

GHCR creates a package private on its first push. Make `vagus-agent-base` and `vagus-agent-orchestrator` public once in each package's settings, or a board's `podman pull` needs a login.

```sh
podman pull ghcr.io/bbangert/vagus-agent-orchestrator:<tag>
```
