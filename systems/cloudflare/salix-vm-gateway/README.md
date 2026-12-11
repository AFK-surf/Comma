# Salix VM Gateway

Cloudflare Worker that starts, keeps alive, and stops Sandbox Containers; Salix owns Workloads, billing, Devices, archive pointers, and start/stop decisions. The Container's station dials Salix `/v1/connect` itself; nothing reaches the Container through the Worker. Internal routes require `x-salix-*` HMAC headers.
Every ensure must arm the SDK alarm that keeps the Durable Object active, or Cloudflare stops the Container. Archives go station → R2 directly; a wake unpacks the signed part manifest before the station starts. A Cloudflare Sandbox backup is not the product archive.

Release: [RELEASE.md](RELEASE.md) (a full Container replacement can destroy a Group disk); instance types in [wrangler.jsonc](wrangler.jsonc). Local `npm test` and `npm run typecheck` prove neither the deployed image nor a restore.
