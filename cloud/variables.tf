variable "service_account_key_file" {
  type        = string
  default     = null
  description = <<-EOT
    Path to (or the contents of) a Yandex SA key file — `yc iam key create ...
    --output sa-key.json`. Optional, and unset in CI: the nightly workflow has
    no static key at all, it exchanges a GitHub OIDC token for a short-lived IAM
    token and exports YC_TOKEN, which the provider reads from the environment.
    Keep it for laptop-driven runs.
  EOT
}

variable "cloud_id" {
  type = string
}

variable "folder_id" {
  type = string
}

variable "runid" {
  type        = string
  description = <<-EOT
    Identifies one run everywhere it has to be identified: the
    `runs/<runid>/` object prefix, the `runid` label that `bench sweep` reads,
    and the suffix on every resource name — so a fleet orphaned by a run that
    died between apply and destroy cannot collide with, or block, the next one.
    The charset is the intersection of two namespaces: Yandex resource names
    reject the underscore that labels accept, and neither accepts uppercase.
  EOT

  validation {
    # 40 keeps "backend0-<runid>" within Yandex's 63-character name limit.
    condition     = can(regex("^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$", var.runid))
    error_message = "runid must be 1-40 characters of [a-z0-9-], starting and ending alphanumeric."
  }
}

variable "service_account_id" {
  type        = string
  description = <<-EOT
    Service account attached to every instance. It needs write access to
    var.bench_bucket and nothing else. This is the ONLY credential path off a
    VM: with it attached, the metadata service mints IAM tokens on demand (see
    metadata_options in main.tf), so no key material for the cloud is ever
    written to a benchmark host. Terraform does not create it or its bucket
    grant — both outlive any single run.
  EOT
}

variable "bench_bucket" {
  type        = string
  description = <<-EOT
    Object Storage bucket holding `runs/<runid>/`. The runner puts payload.tar
    there before apply; the loadgen reads it back and writes log/results.tar/DONE
    to the same prefix. See bench/CONTRACT.md.
  EOT
}

variable "bench_profiles" {
  type        = string
  default     = "c1k,c10k"
  description = "BENCH_PROFILES — comma-separated, run in order, one `bench suite` per profile."
}

variable "bench_proxies" {
  type = string
  # Matches nightly.yml's default (see commands.zig parseProxies).
  default     = "zoxy,haproxy,nginx,pingora,envoy"
  description = "BENCH_PROXIES — comma-separated, passed straight to `bench suite --proxies`."
}

variable "bench_zoxy_ref" {
  type        = string
  default     = ""
  description = "BENCH_ZOXY_REF — a zoxy commit or tag built from source (ReleaseSafe, x86_64_v3) in place of the latest release, for a test run. Empty: the release."
}

variable "zone" {
  type        = string
  default     = "ru-central1-a"
  description = <<-EOT
    Single zone for every host — cross-zone RTT would be a hidden variable, and
    with a backend POOL it would be a per-member one: the proxy would be
    round-robining across origins at different distances, so its throughput
    would depend on which member each request happened to draw.
  EOT
}

variable "platform_id" {
  type    = string
  default = "standard-v3" # keep every role on ONE platform
}

variable "docker_version" {
  type    = string
  default = "28.0" # apt version prefix pinned by cloud-init; same compose CLI everywhere
}

variable "disk_size" {
  type    = number
  default = 30
}

variable "image_id" {
  type        = string
  default     = "fd8dcjve5vsdhbqs6nqj" # ubuntu-2404-lts-oslogin, pinned at fleet creation.
  description = <<-EOT
    Boot disk image, pinned rather than resolved live from the
    ubuntu-2404-lts-oslogin family. Yandex republishes that family
    periodically; resolving it live means an UNRELATED apply (e.g. a core-
    count bump) silently picks up a newer image, which changes
    boot_disk.image_id and forces a destroy+recreate of every host (new
    external IPs, lost disks) instead of the in-place resize
    allow_stopping_for_update is there for. Bump this deliberately.

    A nightly fleet is recreated anyway, so the destroy+recreate no longer
    hurts — but the image is still pinned, because an image that changes under
    you changes the kernel and therefore the numbers, and a benchmark that
    silently re-baselines itself overnight is worse than one that fails.
  EOT
}

# Sizing: the proxy's unit gets 1 CPU on core 0 whatever the VM size; the
# spare cores take everything else (`bench native isolate` confines the
# host's services to them, the exporter included) and speed up `docker build`.
# CAVEAT: standard-v3 scales NIC bandwidth with vCPUs, and proxied traffic
# crosses it twice (~1.8 Gbps at 21.6k rps of 10 KiB). If numbers rise after a
# core change, they were NIC-limited.
variable "proxy_cores" {
  type    = number
  default = 4
}
variable "proxy_memory" {
  type    = number
  default = 8
}
# PER BACKEND, four of them: 2 cores each so the pool really balances, 8 total
# so it stays off the critical path. That is asserted, not measured: if a proxy
# plateaus at a round number, restore `direct` from git history.
variable "backend_cores" {
  type    = number
  default = 2
}
variable "backend_memory" {
  type    = number
  default = 4
}
variable "loadgen_cores" {
  type    = number
  default = 4
}
variable "loadgen_memory" {
  type    = number
  default = 8
}
