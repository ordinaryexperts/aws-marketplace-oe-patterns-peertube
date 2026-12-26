#!/bin/bash
# Packer's execute_command runs this as `bash <path>`, which ignores shebang
# flags, so stop on errors explicitly: a failed step must fail the build
# instead of shipping a broken AMI.
set -euxo pipefail

# aws-marketplace-utilities release with the shared pre/postinstall scripts
SCRIPT_VERSION=1.13.0
SCRIPT_PREINSTALL=debian_13_preinstall.sh
SCRIPT_POSTINSTALL=debian_13_postinstall.sh

# preinstall steps
curl -fO "https://raw.githubusercontent.com/ordinaryexperts/aws-marketplace-utilities/$SCRIPT_VERSION/packer_provisioning_scripts/$SCRIPT_PREINSTALL"
chmod +x "$SCRIPT_PREINSTALL"
./"$SCRIPT_PREINSTALL" --use-graviton
rm $SCRIPT_PREINSTALL

#
# PeerTube configuration
#

# aws cloudwatch
# PeerTube logs "User password: <password>" when it creates the root admin on
# first start (to peertube.log, and through the console/journal to syslog).
# user_data.sh never gives PeerTube the real password, and these filters keep
# the throwaway one it generates out of CloudWatch as well.
cat <<EOF > /opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json
{
  "agent": {
    "metrics_collection_interval": 60,
    "run_as_user": "root",
    "logfile": "/opt/aws/amazon-cloudwatch-agent/logs/amazon-cloudwatch-agent.log"
  },
  "metrics": {
    "metrics_collected": {
      "collectd": {
        "metrics_aggregation_interval": 60
      },
      "disk": {
        "measurement": ["used_percent"],
        "metrics_collection_interval": 60,
        "resources": ["*"]
      },
      "mem": {
        "measurement": ["mem_used_percent"],
        "metrics_collection_interval": 60
      }
    },
    "append_dimensions": {
      "ImageId": "\${aws:ImageId}",
      "InstanceId": "\${aws:InstanceId}",
      "InstanceType": "\${aws:InstanceType}",
      "AutoScalingGroupName": "\${aws:AutoScalingGroupName}"
    }
  },
  "logs": {
    "logs_collected": {
      "files": {
        "collect_list": [
          {
            "file_path": "/opt/aws/amazon-cloudwatch-agent/logs/amazon-cloudwatch-agent.log",
            "log_group_name": "ASG_SYSTEM_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/opt/aws/amazon-cloudwatch-agent/logs/amazon-cloudwatch-agent.log",
            "timezone": "UTC"
          },
          {
            "file_path": "/var/log/dpkg.log",
            "log_group_name": "ASG_SYSTEM_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/var/log/dpkg.log",
            "timezone": "UTC"
          },
          {
            "file_path": "/var/log/apt/history.log",
            "log_group_name": "ASG_SYSTEM_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/var/log/apt/history.log",
            "timezone": "UTC"
          },
          {
            "file_path": "/var/log/cloud-init.log",
            "log_group_name": "ASG_SYSTEM_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/var/log/cloud-init.log",
            "timezone": "UTC"
          },
          {
            "file_path": "/var/log/cloud-init-output.log",
            "log_group_name": "ASG_SYSTEM_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/var/log/cloud-init-output.log",
            "timezone": "UTC"
          },
          {
            "file_path": "/var/log/auth.log",
            "log_group_name": "ASG_SYSTEM_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/var/log/auth.log",
            "timezone": "UTC"
          },
          {
            "file_path": "/var/log/syslog",
            "log_group_name": "ASG_SYSTEM_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/var/log/syslog",
            "timezone": "UTC",
            "filters": [
              {
                "type": "exclude",
                "expression": "User password:"
              }
            ]
          },
          {
            "file_path": "/var/log/amazon/ssm/amazon-ssm-agent.log",
            "log_group_name": "ASG_SYSTEM_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/var/log/amazon/ssm/amazon-ssm-agent.log",
            "timezone": "UTC"
          },
          {
            "file_path": "/var/log/amazon/ssm/errors.log",
            "log_group_name": "ASG_SYSTEM_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/var/log/amazon/ssm/errors.log",
            "timezone": "UTC"
          },
          {
            "file_path": "/var/log/nginx/peertube.access.log",
            "log_group_name": "ASG_APP_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/var/log/nginx/peertube.access.log",
            "timezone": "UTC"
          },
          {
            "file_path": "/var/log/nginx/peertube.error.log",
            "log_group_name": "ASG_APP_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/var/log/nginx/peertube.error.log",
            "timezone": "UTC"
          },
          {
            "file_path": "/var/www/peertube/storage/logs/peertube.log",
            "log_group_name": "ASG_APP_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/var/www/peertube/storage/logs/peertube.log",
            "timezone": "UTC",
            "filters": [
              {
                "type": "exclude",
                "expression": "User password:"
              }
            ]
          },
          {
            "file_path": "/var/www/peertube/storage/logs/peertube-audit.log",
            "log_group_name": "ASG_APP_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/var/www/peertube/storage/logs/peertube-audit.log",
            "timezone": "UTC"
          },
          {
            "file_path": "/var/log/peertube-manual-migrations.log",
            "log_group_name": "ASG_APP_LOG_GROUP_PLACEHOLDER",
            "log_stream_name": "{instance_id}-/var/log/peertube-manual-migrations.log",
            "timezone": "UTC"
          }
        ]
      }
    },
    "log_stream_name": "{instance_id}"
  }
}
EOF

# https://github.com/Chocobozzz/PeerTube/releases
VERSION=v9.0.1

apt-get update
apt-get -y install curl sudo unzip vim

# install node 22.x from NodeSource (Debian 13's own nodejs is 20.x, too old)
# -f: a failed download must fail the build, not fall back to Debian's nodejs
curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
apt-get install -y nodejs
# PeerTube 9.0 supports Node.js >= 22.22 < 25; the pattern stays on 22.x
node -e 'const [maj, min] = process.versions.node.split(".").map(Number); if (maj !== 22 || min < 22) { console.error("Node.js " + process.versions.node + " is not supported by PeerTube 9 (need >= 22.22 < 23)"); process.exit(1) }'

# install ffmpeg (Debian 13: 7.1.x; PeerTube needs >= 4.3)
apt-get install -y ffmpeg
# PeerTube's default VOD and live transcoding profiles encode with libx264 and
# aac; fail the build if this ffmpeg can't
ffmpeg -hide_banner -encoders > /tmp/ffmpeg-encoders.txt
grep -qw libx264 /tmp/ffmpeg-encoders.txt
grep -qw aac /tmp/ffmpeg-encoders.txt
rm /tmp/ffmpeg-encoders.txt

# install pnpm (PeerTube >= 8.0 replaced yarn with pnpm)
npm install --global pnpm

apt-get -y install        \
        nginx             \
        postgresql-client \
        python3-dev       \
        python-is-python3 \
        openssl           \
        g++               \
        make              \
        git               \
        cron              \
        wget

# Fixed UID/GID: the data EBS volume (/data/storage, /data/config) moves
# between instances and AMIs on stack updates, and its files must stay owned
# by peertube. 1001 is what the Ubuntu-based AMIs (<= 3.2.1) gave it
# (useradd's first free UID after the image's ubuntu user); fail the build if
# it is taken rather than silently picking another.
mkdir -p /var/www
groupadd --gid 1001 peertube
useradd -m -d /var/www/peertube -s /bin/bash --uid 1001 --gid 1001 peertube
chmod 755 /var/www/peertube
cd /var/www/peertube
sudo -u peertube mkdir versions
cd /var/www/peertube/versions
sudo -u peertube wget -q "https://github.com/Chocobozzz/PeerTube/releases/download/${VERSION}/peertube-${VERSION}.zip"
sudo -u peertube unzip -q peertube-${VERSION}.zip && sudo -u peertube rm peertube-${VERSION}.zip
cd /var/www/peertube
sudo -u peertube ln -s versions/peertube-${VERSION} ./peertube-latest
cd ./peertube-latest && sudo -H -u peertube npm run install-node-dependencies -- --production

apt-get -y install python3-boto3
cat <<EOF > /root/check-secrets.py
#!/usr/bin/env python3

import boto3
import json
import subprocess
import sys

region_name = sys.argv[1]
secret_name = sys.argv[2]

client = boto3.client("secretsmanager", region_name=region_name)
response = client.list_secrets(
  Filters=[{"Key": "name", "Values": [secret_name]}]
)
arn = response["SecretList"][0]["ARN"]
response = client.get_secret_value(
  SecretId=arn
)
current_secret = json.loads(response["SecretString"])
needs_update = False
if not 'app_key' in current_secret:
  needs_update = True
  cmd = "random_value=\$(seed=\$(date +%s%N); tr -dc '[:alnum:]' < /dev/urandom | head -c 32; echo \$seed | sha256sum | awk '{print substr(\$1, 1, 32)}'); echo \$random_value"
  output = subprocess.run(cmd, stdout=subprocess.PIPE, shell=True).stdout.decode('utf-8').strip()
  current_secret['app_key'] = output
if not 'root_password' in current_secret:
  needs_update = True
  cmd = "random_value=\$(seed=\$(date +%s%N); tr -dc '[:alnum:]' < /dev/urandom | head -c 16; echo \$seed | sha256sum | awk '{print substr(\$1, 1, 16)}'); echo \$random_value"
  output = subprocess.run(cmd, stdout=subprocess.PIPE, shell=True).stdout.decode('utf-8').strip()
  current_secret['root_password'] = output
# values generated before 3.2.0 kept the generator's trailing newline;
# every consumer reads them through \$(...), which strips it, so the stored
# value didn't match the actual root password. Normalize in place.
for key in ('app_key', 'root_password'):
  if current_secret[key] != current_secret[key].strip():
    needs_update = True
    current_secret[key] = current_secret[key].strip()
if needs_update:
  client.update_secret(
    SecretId=arn,
    SecretString=json.dumps(current_secret)
  )
else:
  print('Secrets already generated - no action needed.')
EOF
chown root:root /root/check-secrets.py
chmod 744 /root/check-secrets.py

# Gives the PeerTube root admin its password without PeerTube ever seeing it.
# PeerTube creates root on its first start against an empty database and logs
# "User password: <password>", so it must never be given the real one (as
# PT_INITIAL_ROOT_PASSWORD, which would also sit in the mode-644 unit file).
# user_data.sh runs `check` before starting PeerTube and `set` once the API
# answers. Passwords are read from the root-only /opt/oe/patterns/*.json and
# only ever passed on stdin, never on a command line, in the environment or in
# a log.
cat <<'EOF' > /root/peertube-root-password.sh
#!/bin/bash
# usage: peertube-root-password.sh check <db-host>
#          prints "set" if the database has no PeerTube users yet (PeerTube
#          will create root with a throwaway password), "keep" if it has
#          users (stack update, instance replacement: root keeps the password
#          its owner set); exits 1 if the database can't be checked.
#        peertube-root-password.sh set <hostname>
#          sets root's password to root_password from the instance secret
#          with PeerTube's reset-password script, then checks a root login
#          through the local API; exits 1 if the login fails.
set -u
umask 077

check() {
  local db_host=$1 pgpass table_exists users_exist
  pgpass=$(mktemp)
  trap 'rm -f "$pgpass"' RETURN
  printf '%s:5432:peertube:peertube:%s\n' "$db_host" "$(jq -r .password /opt/oe/patterns/secret.json)" > "$pgpass"
  table_exists=$(PGPASSFILE=$pgpass psql -U peertube -h "$db_host" -d peertube -tAc "SELECT to_regclass('public.\"user\"') IS NOT NULL") || return 1
  if [ "$table_exists" = "f" ]; then echo set; return 0; fi
  [ "$table_exists" = "t" ] || return 1
  users_exist=$(PGPASSFILE=$pgpass psql -U peertube -h "$db_host" -d peertube -tAc 'SELECT EXISTS (SELECT 1 FROM "user")') || return 1
  case "$users_exist" in
    f) echo set;;
    t) echo keep;;
    *) return 1;;
  esac
}

set_password() {
  local hostname=$1 client status
  # reset-password exits 0 even when saving fails, so the login below is the check
  (cd /var/www/peertube/peertube-latest && jq -r .root_password /opt/oe/patterns/instance.json \
    | sudo -u peertube NODE_CONFIG_DIR=/var/www/peertube/config NODE_ENV=production \
        node dist/scripts/reset-password.js -u root)
  client=$(curl -sf -H "Host: $hostname" http://127.0.0.1:9000/api/v1/oauth-clients/local) || return 1
  status=$(jq -j .root_password /opt/oe/patterns/instance.json | curl -s -o /dev/null -w '%{http_code}' \
    -H "Host: $hostname" \
    --data-urlencode "client_id=$(echo "$client" | jq -r .client_id)" \
    --data-urlencode "client_secret=$(echo "$client" | jq -r .client_secret)" \
    --data-urlencode grant_type=password \
    --data-urlencode username=root \
    --data-urlencode password@- \
    http://127.0.0.1:9000/api/v1/users/token)
  echo "root login check: HTTP $status"
  [ "$status" = "200" ]
}

case "${1:-}" in
  check) check "$2";;
  set) set_password "$2";;
  *) echo "usage: $0 check <db-host> | set <hostname>" >&2; exit 2;;
esac
EOF
chown root:root /root/peertube-root-password.sh
chmod 700 /root/peertube-root-password.sh

# post install steps
curl -fO "https://raw.githubusercontent.com/ordinaryexperts/aws-marketplace-utilities/$SCRIPT_VERSION/packer_provisioning_scripts/$SCRIPT_POSTINSTALL"
chmod +x "$SCRIPT_POSTINSTALL"
./"$SCRIPT_POSTINSTALL"
rm $SCRIPT_POSTINSTALL
