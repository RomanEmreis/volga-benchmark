# Volga benchmark

The benchmark runs Volga and `wrk` in separate Linux containers on a private
Docker or Podman network. Docker is the default engine. The containers receive
non-overlapping CPU sets. When the VM exposes CPU topology, all SMT siblings of
a physical core stay in the same set.
The Volga runtime image uses a standard release build in a shell-free
distroless glibc image; the `wrk` image is based on Alpine. musl is intentionally
avoided because its allocator materially changes this multi-threaded
benchmark's throughput.

## Run on Windows

Start Docker Desktop, then run from PowerShell 5.1 or later:

```powershell
powershell -File ./bench.ps1
```

Use Podman instead:

```powershell
podman machine start
powershell -File ./bench.ps1 -Engine podman
```

Defaults: 256 connections, 30 seconds of measurement after a 10 second warmup,
and a 60/40 physical-core split between Volga and `wrk`. Raw `wrk` output and run
metadata are written to `bench-results/<timestamp>/`.

Useful overrides:

```powershell
# Longer run with more connections
powershell -File ./bench.ps1 -Connections 512 -Duration 60s -WarmupDuration 15s

# Explicit affinity (both sets are required and must not overlap)
powershell -File ./bench.ps1 -ServerCpus 0-7 -WrkCpus 8-11 -Threads 4

# Reuse images already built by the selected engine
powershell -File ./bench.ps1 -NoBuild

# Start the measured run immediately after the readiness check
powershell -File ./bench.ps1 -NoBuild -SkipWarmup -Threads 10 -Connections 512

# Disable wrk latency distribution collection
powershell -File ./bench.ps1 -NoBuild -NoLatency -Threads 10 -Connections 512
```

The readiness check sends one HTTP request. `-SkipWarmup` omits the separate
load-generating warmup run. When warmup is enabled, it uses the same `--latency`
mode as the measured run so their displayed throughput is comparable.

## Run on macOS or Linux

The same Bash script supports both platforms. Docker is the default engine:

```bash
bash ./bench.sh --threads 10 --connections 512
```

Use already-built Docker images and skip warmup:

```bash
bash ./bench.sh --no-build --skip-warmup --threads 10 --connections 512
```

Disable latency distribution collection for both warmup and measurement:

```bash
bash ./bench.sh --no-build --no-latency --threads 10 --connections 512
```

Use Podman instead:

```bash
bash ./bench.sh --engine podman --threads 10 --connections 512
```

On macOS, start Docker Desktop or the Podman machine first. On native Linux,
start the selected engine's service/socket. Run `bash ./bench.sh --help` for the
complete option list. Docker and Podman keep separate image stores, so the first
run with each engine must omit `--no-build`.

To let a Podman VM see every logical CPU available to Windows, opt in to a
machine restart. This option is not available for Docker Desktop:

```powershell
powershell -File ./bench.ps1 -Engine podman -TuneMachine
```

`-TuneMachine` changes the named Podman machine globally and restarts it. Add
`-MachineMemoryMB 8192` only when the current VM memory is insufficient; this
minimal benchmark is CPU-bound and does not benefit from excessive memory.

The service port is deliberately not published to Windows. Traffic remains on
the engine's private bridge, avoiding host port forwarding. CPU pinning prevents
the two containers from being scheduled on the same logical CPUs, but Windows,
the VM, and kernel/network work still contribute some noise. Close other
CPU-heavy work and compare several runs rather than relying on one sample.

Neither container has a CPU quota or memory limit. The script also removes the
container PID limit and raises `nofile`. Docker Desktop resources are configured
in Docker Desktop; `-Engine podman -TuneMachine` controls the Podman VM CPU
ceiling when needed.
