# Unreleased

* Upgrade oe-patterns-cdk-common 4.9.0 -> 4.12.0. Deleting the stack now schedules the `<stack name>/instance/credentials` secret (SES SMTP credentials) for deletion with a 7-day recovery window; before, it was left behind. To keep it, restore it within 7 days with `aws secretsmanager restore-secret --secret-id <stack name>/instance/credentials`. Stack updates never delete it. No other resource changes.
* aws-marketplace-utilities provisioning scripts 1.13.0 -> 1.16.1: the AMI no longer contains qemu (`qemu-utils` and the `cloud-image-utils` / `cloud-utils` / `cloud-initramfs-growroot` packages that pulled it in). Root volume growth still works through cloud-init.
* devenv image 2.8.7 -> 2.8.9 (build and publish tooling only; no change to the deployed stack)
* `make update-common` fetches common.mk from aws-marketplace-utilities 1.16.1

# 3.3.0

* Upgrade PeerTube from v9.0.0 to v9.0.1
  * Security: a failed video import no longer writes the import proxy's credentials to the import log. If you added proxies under `import.videos.http.proxies` and your instance's users are not trusted, rotate those proxy credentials after the update. The stack does not configure any proxies.
  * Security: account imports check the file extension of actor images, the watch-video endpoint accepts only video UUIDs to prevent video enumeration (GHSA-fvf4-cjf9-v93m), and other hardening.
  * Fixes: slow uploads over HTTP/2 (PeerTube's nginx template, which the stack uses, now sets `client_body_buffer_size`), a broken Content Security Policy when object storage is enabled (as it is in this stack), the player crashing after several seeks, broken search indexing with automatic-tag blocking, live streams with object storage, and plugin logs not reaching the log file.
  * No database migrations, no manual migration script and no configuration changes.
* Base image is now Debian 13 (trixie) instead of Ubuntu 24.04: Debian provides free security updates for the full package set, where Ubuntu LTS gates many fixes (ffmpeg's among them) behind Ubuntu Pro. ffmpeg now comes from Debian 13; Node.js stays on 22.x from NodeSource.
* The default SSH user is now `admin` (was `ubuntu`). Session Manager access is unchanged.
* The stack update replaces the EC2 instance. The data volume, database, Redis and S3 contents are kept, and the `root` password is not changed. The `peertube` user keeps the same UID/GID (1001), so files on the data volume keep their owner.
* Upgrade aws-marketplace-utilities packer scripts (`SCRIPT_VERSION`) 1.12.0 -> 1.13.0 (Debian 13 provisioning scripts)
* Bump versioned AMI parameter to `AsgAmiIdv330`

# 3.2.1

* Security fix: the PeerTube `root` administrator password was written to CloudWatch Logs. All versions from 1.0.0 to 3.2.0 are affected.
  * What leaked: the `root_password` value from the `<stack>/instance/credentials` secret in Secrets Manager. That is the initial password of the PeerTube `root` admin account.
  * Where: when PeerTube created the `root` account on a new stack's first boot, it logged the line `User password: <password>`. That line went to `/var/www/peertube/storage/logs/peertube.log` and, through the PeerTube service's console output, to `/var/log/syslog`. The CloudWatch agent shipped both files to the stack's log groups: `peertube.log` to the app log group and `syslog` to the system log group, both kept for 2 years. The log line was written once, when the account was created. Stack updates and instance replacements did not log it again.
  * Also: the password was set as `PT_INITIAL_ROOT_PASSWORD` in the systemd unit `/etc/systemd/system/peertube.service`. Any local user on the instance could read that file, and `systemctl show peertube` displayed it. This stayed on the instance and was not sent to CloudWatch.
  * Fix: PeerTube no longer receives the real password at all. It creates `root` with a throwaway password that it generates itself. Once the API answers, the instance sets `root_password` with PeerTube's `reset-password` script, passing the value on standard input. The instance then logs in as `root` through the local API to check it, and the stack fails if that login fails. On a stack update or instance replacement, the database already has its users, so the `root` password is left unchanged.
  * Fix: the CloudWatch agent now drops log lines that contain `User password:` from `peertube.log` and `syslog`, so the throwaway password does not reach CloudWatch either.
  * Fix: `/opt/oe/patterns/secret.json` and `instance.json` hold the database password and the instance credentials. They are now created readable by root only (mode 600; they were 644).
* Action required for existing stacks. Do both steps after updating the stack to 3.2.1, so that no instance still holds the old unit file:
  1. Change the PeerTube `root` password. Log in to PeerTube as `root`, open My account > Settings, and use "Change password". If you have already changed it since the stack was created, the leaked value no longer works, but still do step 2. The `root_password` value in Secrets Manager is not updated by this. Treat it as the original password only.
  2. Delete the affected log streams. CloudWatch cannot delete single log events, so delete the whole stream. The log groups are kept when a stack is deleted, so do this for deleted stacks too.
     * Console: open CloudWatch > Log groups. Open the group whose name starts with `<stack>-AsgAppLogGroup`, select every stream ending in `-/var/www/peertube/storage/logs/peertube.log`, and choose Delete. Then open the group starting with `<stack>-AsgSystemLogGroup` and delete every stream ending in `-/var/log/syslog`. These streams also hold the rest of those logs.
     * AWS CLI (set `STACK` to your stack name; for a deleted stack, set `APP_LG` and `SYS_LG` to the log group names instead):
       ```
       STACK=<your stack name>
       APP_LG=$(aws cloudformation describe-stack-resource --stack-name "$STACK" --logical-resource-id AsgAppLogGroup --query StackResourceDetail.PhysicalResourceId --output text)
       SYS_LG=$(aws cloudformation describe-stack-resource --stack-name "$STACK" --logical-resource-id AsgSystemLogGroup --query StackResourceDetail.PhysicalResourceId --output text)
       for s in $(aws logs describe-log-streams --log-group-name "$APP_LG" --query "logStreams[?ends_with(logStreamName, '-/var/www/peertube/storage/logs/peertube.log')].logStreamName" --output text); do
         aws logs delete-log-stream --log-group-name "$APP_LG" --log-stream-name "$s"
       done
       for s in $(aws logs describe-log-streams --log-group-name "$SYS_LG" --query "logStreams[?ends_with(logStreamName, '-/var/log/syslog')].logStreamName" --output text); do
         aws logs delete-log-stream --log-group-name "$SYS_LG" --log-stream-name "$s"
       done
       ```
     * The commands also delete the current instance's streams; the CloudWatch agent creates them again on its next write.
     * If you export these log groups elsewhere (S3, subscription filters, a SIEM), delete the line from those copies too.
     * The line also stays in `/var/www/peertube/storage/logs/peertube.log` (or a rotated `peertube*.log`) on the instance's data volume until PeerTube rotates it out. 3.2.1 no longer ships it to CloudWatch, and once step 1 is done the old password no longer works.
* Fix: a new stack could fail on first boot if the instance read the Redis address before the Redis cluster had one. The instance now waits up to 5 minutes for the Redis cluster to be available (oe-patterns-cdk-common's `wait_for_endpoint_user_data()`). It previously did a single lookup without waiting or checking the result.
* The Auto Scaling group's signal timeout is now 35 minutes (was 30) to cover the Redis wait.
* The system log group (`<stack>-AsgSystemLogGroup-...`: cloud-init, syslog, auth.log and other OS logs) now keeps logs for 90 days instead of 2 years. On stack update its retention changes in place to 90 days, and CloudWatch then deletes events older than 90 days from it. The app log group, which holds `peertube.log`, still keeps 2 years, so delete the affected streams as described above.
* Upgrade oe-patterns-cdk-common 4.7.0 -> 4.9.0
* Upgrade aws-marketplace-utilities packer scripts (`SCRIPT_VERSION`) 1.9.2 -> 1.12.0. The AMI build now runs `apt-get full-upgrade` and purges the build-time kernel, so the AMI ships the current Ubuntu kernel.
* Bump versioned AMI parameter to `AsgAmiIdv321`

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
