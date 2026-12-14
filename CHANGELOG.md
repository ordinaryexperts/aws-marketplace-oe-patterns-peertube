# Unreleased

# 3.2.0

* Upgrade PeerTube from v8.2.3 to v9.0.0
  * Security: v9.0.0 contains low- to high-severity security fixes and hardening that upstream discloses on 2026-12-15.
  * PeerTube 9.0 stores avatars, banners, thumbnails, storyboards, torrents, instance uploads, resumable-upload staging, remote-file cache and redundancy copies in object storage. All of these now go to the stack's assets bucket under their own prefixes (`avatars/`, `thumbnails/`, `storyboards/`, `torrents/`, `uploads/`, `staging/`, `cache/`, `redundancy/`), served through CloudFront. Staging files are written with a private ACL and are never served through CloudFront.
  * Existing avatars, thumbnails and other files stay on the data volume and keep working. To move them to S3, run PeerTube's `create-move-file-storage-job` script after the update.
  * Sensitive admin actions (plugin installation, user role changes, etc.) now ask for the admin password again. This can be disabled with `security.password_confirmation.enabled` in `production.yaml`.
  * REST API change: `POST /api/v1/abuses` now checks that the reporter can see the reported comment and its video.
  * Security (via v8.3.x): v8.2.4 fixes a critical unauthenticated ActivityPub actor URL/key rebinding (GHSA-37jf-59fg-9hpr) and an email-verification bypass. v8.3.1 fixes a critical stored XSS via remote SVG storyboards, a high-severity moderator privilege issue, a private-video metadata leak, an ActivityPub DoS, and SSRF. v8.3.2 fixes a critical RCE in the `sharp` image library and a high-severity federation impersonation bug.
  * PeerTube 8.3 requires PostgreSQL >= 14 (Aurora PostgreSQL 15 is fine) and a one-off manual migration script after its automatic migrations. `user_data.sh` now runs `peertube-8.3.js` on first boot against a database that hasn't had it, then skips it.
  * Automatic migrations at first start can take several minutes on instances with many videos. Plan for downtime during the stack update.
* The instance IAM user can now list multipart uploads on the assets bucket, so PeerTube can abort abandoned resumable uploads instead of leaving their parts in the bucket.
* The AMI build now fails if the installed Node.js isn't supported by PeerTube 9 (>= 22.22, < 23).
* Fix: PeerTube 8.3 moved comment lines and added `socket:` above `redis.hostname` in its example config, which would have silently left Redis pointing at `127.0.0.1` (crash loop, 502 from the ALB). Every `production.yaml` edit in `user_data.sh` is now scoped to its YAML block and matched by indentation, and a new unit test (`test_user_data_config.py`) checks each value against the pinned PeerTube version's example config.
* Fix: the ASG signal now reports whether PeerTube's API actually answers (waiting up to 20 minutes), not whether `systemctl restart` returned. A deploy whose app never comes up now fails instead of succeeding with a 502. The ASG create/update signal timeout is raised from 15 to 30 minutes to cover upgrade migrations.
* Fix: the generated `root_password` (and `app_key`) in the `<stack>/instance/credentials` secret were stored with a trailing newline, so the value in Secrets Manager wasn't exactly the root password PeerTube was given. New values are generated without it, and existing values are normalized in place at boot. The password itself doesn't change.
* The manual-migration output is shipped to CloudWatch (`{instance_id}-/var/log/peertube-manual-migrations.log` in the app log group).
* Upgrade oe-patterns-cdk-common 4.5.2 -> 4.7.0: Aurora PostgreSQL 15.13 -> 15.19 (15.13 reaches end of standard support 2026-12-31). The stack update upgrades the cluster in place; the database is offline for a few minutes, so run it in a maintenance window.
* Bump versioned AMI parameter to `AsgAmiIdv320`

* Flatten Marketplace pricing to $0.02/hr across all instance dimensions

# 3.1.2

* Fix the underlying cause of the 502-on-launch bug that 3.1.1 attempted (and failed) to fix. The redis `hostname`/`port` were still resolving empty because `Fn::GetAtt RedisCluster.RedisEndpoint.{Address,Port}` returns an empty string whenever `NumCacheNodes` is a CloudFormation parameter `Ref` rather than a literal `1` (a CloudFormation limitation, not a dependency-ordering race, so 3.1.1's explicit ASG-on-Redis dependency did not help). `user_data.sh` now looks up the Redis endpoint at boot via `aws elasticache describe-cache-clusters` (same pattern already used for the DB secret) instead of relying on that attribute.
* No install-script changes in this release; AMI rebuilt from the same PeerTube v8.2.3 install script as 3.1.1 (AWS Marketplace requires a distinct AMI ID per submitted version).

# 3.1.1

* Fix a CloudFormation dependency-ordering bug where the ASG could launch before the ElastiCache Redis cluster's endpoint attributes (`RedisEndpoint.Address`/`.Port`) were resolved, leaving newly-launched instances with an empty `redis:` section in `config/production.yaml`. PeerTube would then crash-loop on startup (ioredis `ERR_MISSING_ARGS`), which surfaced as a 502 Bad Gateway from the ALB since nginx's `/elb-check` health check doesn't depend on the PeerTube app being up. The ASG now has an explicit CDK dependency on the Redis cluster, mirroring the existing dependency on the database.
* No install-script changes in this release; AMI rebuilt from the same PeerTube v8.2.3 install script as 3.1.0 (AWS Marketplace requires a distinct AMI ID per submitted version).

# 3.1.0

* Upgrade to PeerTube v8.2.3 (from v8.1.5)
  * Security: v8.1.6 fixed a SQL injection vulnerability that was actively exploited in the wild since 2026-05-18 (attackers used it to mint root tokens and install a malicious plugin). Deployments on v8.1.5 or earlier should upgrade promptly.
  * v8.2.2/v8.2.3 include further security fixes: ActivityPub actor/host validation on `Update` activities, HLS object-storage path validation, P2P segment validator hardening, OAuth token redaction in debug logs
  * No `config/production.yaml` schema changes in the sections this pattern patches (object_storage, database, redis, smtp, signup, admin, transcoding); no manual migration steps required
* Bump AMI parameter to `AsgAmiIdv310`

# 3.0.0

* Upgrade to PeerTube v8.1.5
  * Upstream replaced `yarn` with `pnpm`; install script now uses `npm run install-node-dependencies`
  * Manual post-upgrade migration required for existing deployments - see https://github.com/Chocobozzz/PeerTube/releases/tag/v8.0.0 (run `peertube-8.0.js` after the v8 database migration completes)
  * New `object_storage.captions` bucket configuration wired to the same S3 bucket + CloudFront distribution
* Upgrade base AMI from Ubuntu 22.04 to Ubuntu 24.04 (Noble Numbat)
* Upgrade to OE devenv version 2.8.3
* Upgrade to OE Common Constructs version 4.5.1
  * Aurora PostgreSQL upgraded 15.4 -> 15.13 (causes brief downtime on stack update)
  * ElastiCache Redis upgraded 6.2 -> 7.0
* Upgrade to aws-cdk-lib 2.225.0
* Introduce versioned AMI parameter (`AsgAmiIdv300`) so CloudFormation treats each release's AMI swap as a parameter change

# 2.1.0

* Upgrade to PeerTube v7.0.1
* Upgrade to Node.js v22.x
* Upgrade to OE Common Constructs version 4.1.9
* Downgrade to Ubuntu system FFMPEG version 4.4.2

# 2.0.0

* Upgrade to PeerTube version 6.1.0
* Upgrade to FFMPEG version 6.0.1
* Upgrade to OE Common Constructs version 3.20.0
  * Upgrade to Postgres Aurora 15.4
* Upgrade to OE devenv version 2.5.1
  * Update pricing

# 1.1.0

* Fix issue with ALB when creating VPC
* Upgrade to PeerTube version 5.2.0

# 1.0.0

* Initial development
* Graviton support
* CloudFront support
