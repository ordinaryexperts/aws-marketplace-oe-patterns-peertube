#!/bin/bash

# aws cloudwatch
sed -i 's/ASG_APP_LOG_GROUP_PLACEHOLDER/${AsgAppLogGroup}/g' /opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json
sed -i 's/ASG_SYSTEM_LOG_GROUP_PLACEHOLDER/${AsgSystemLogGroup}/g' /opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json
systemctl enable amazon-cloudwatch-agent
systemctl start amazon-cloudwatch-agent

# reprovision if access key is rotated
# access key serial: ${SesInstanceUserAccessKeySerial}

# apache
openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
  -keyout /etc/ssl/private/nginx-selfsigned.key \
  -out /etc/ssl/certs/nginx-selfsigned.crt \
  -subj '/CN=localhost'

mkdir -p /opt/oe/patterns

# secretsmanager
# secret.json and instance.json hold credentials: create them root-only
umask 077
SECRET_ARN="${DbSecretArn}"
echo $SECRET_ARN > /opt/oe/patterns/secret-arn.txt
SECRET_NAME=$(aws secretsmanager list-secrets --query "SecretList[?ARN=='$SECRET_ARN'].Name" --output text)
echo $SECRET_NAME > /opt/oe/patterns/secret-name.txt

aws ssm get-parameter \
    --name "/aws/reference/secretsmanager/$SECRET_NAME" \
    --with-decryption \
    --query Parameter.Value \
| jq -r . > /opt/oe/patterns/secret.json

DB_PASSWORD=$(cat /opt/oe/patterns/secret.json | jq -r .password)
DB_USERNAME=$(cat /opt/oe/patterns/secret.json | jq -r .username)

/root/check-secrets.py ${AWS::Region} ${InstanceSecretName}

aws ssm get-parameter \
    --name "/aws/reference/secretsmanager/${InstanceSecretName}" \
    --with-decryption \
    --query Parameter.Value \
| jq -r . > /opt/oe/patterns/instance.json

ACCESS_KEY_ID=$(cat /opt/oe/patterns/instance.json | jq -r .access_key_id)
APP_KEY=$(cat /opt/oe/patterns/instance.json | jq -r .app_key)
SECRET_ACCESS_KEY=$(cat /opt/oe/patterns/instance.json | jq -r .secret_access_key)
SMTP_PASSWORD=$(cat /opt/oe/patterns/instance.json | jq -r .smtp_password)
ROOT_PASSWORD=$(cat /opt/oe/patterns/instance.json | jq -r .root_password)
umask 022

echo "${DbCluster.Endpoint.Address}:5432:peertube:peertube:$DB_PASSWORD" > /root/.pgpass
chmod 600 /root/.pgpass
psql -U peertube -h ${DbCluster.Endpoint.Address} -d peertube -c "CREATE EXTENSION IF NOT EXISTS pg_trgm"
psql -U peertube -h ${DbCluster.Endpoint.Address} -d peertube -c "CREATE EXTENSION IF NOT EXISTS unaccent"
# PeerTube creates the root admin on its first start against an empty database
# and logs the admin's password when it does. So PeerTube is never given the
# real password (no PT_INITIAL_ROOT_PASSWORD): it creates root with a throwaway
# generated password, and once the API answers, root_password is set through
# PeerTube's reset-password script on stdin. An existing database (stack update,
# instance replacement) keeps its users and the password its owner set.
# ROOT_PASSWORD_ACTION stays "error" if the database can't be checked.
ROOT_PASSWORD_ACTION=error
if USER_TABLE_EXISTS=$(psql -U peertube -h ${DbCluster.Endpoint.Address} -d peertube -tAc "SELECT to_regclass('public.\"user\"') IS NOT NULL"); then
    if [ "$USER_TABLE_EXISTS" = "f" ]; then
        ROOT_PASSWORD_ACTION=set
    elif USERS_EXIST=$(psql -U peertube -h ${DbCluster.Endpoint.Address} -d peertube -tAc 'SELECT EXISTS (SELECT 1 FROM "user")'); then
        if [ "$USERS_EXIST" = "f" ]; then
            ROOT_PASSWORD_ACTION=set
        elif [ "$USERS_EXIST" = "t" ]; then
            ROOT_PASSWORD_ACTION=keep
        fi
    fi
fi
echo "root password action: $ROOT_PASSWORD_ACTION"
rm /root/.pgpass

mkdir -p /data/storage
chown peertube:peertube /data/storage
cd /var/www/peertube
ln -s /data/storage storage

mkdir -p /data/config
chown peertube:peertube /data/config
chmod 750 /data/config
ln -s /data/config config

# sets REDIS_HOST / REDIS_PORT for the redis: edits below
# REDIS_ENDPOINT_WAIT

sudo -u peertube cp peertube-latest/config/default.yaml config/default.yaml
sudo -u peertube cp peertube-latest/config/production.yaml.example config/production.yaml
sed -i 's/example.com/${Hostname}/g' config/production.yaml
# Each edit below is scoped to its top-level YAML block ("/^key:/,/^[a-z_]/")
# and matches the 2-space-indented child key, so comments or keys that
# upstream adds inside a block (e.g. v8.3 added comment lines + `socket:`
# above redis.hostname) can't silently turn an edit into a no-op.
sed -i "/^secrets:/,/^[a-z_]/ s/^  peertube: ''/  peertube: '$APP_KEY'/" config/production.yaml

# database
sed -i "/^database:/,/^[a-z_]/ {
  s/^  hostname: '127.0.0.1'/  hostname: '${DbCluster.Endpoint.Address}'/
  s/^  suffix: '_prod'/  name: 'peertube'/
  s|^  password: 'peertube'|  password: '$DB_PASSWORD'|
}" config/production.yaml

# redis (REDIS_HOST / REDIS_PORT come from the endpoint wait above)
sed -i "/^redis:/,/^[a-z_]/ {
  s/^  hostname: '127.0.0.1'/  hostname: '$REDIS_HOST'/
  s/^  port: 6379/  port: $REDIS_PORT/
}" config/production.yaml

# smtp (SES)
sed -i "/^smtp:/,/^[a-z_]/ {
  s/^  hostname: null/  hostname: 'email-smtp.${AWS::Region}.amazonaws.com'/
  s/^  port: 465/  port: 587/
  s/^  username: null/  username: '$ACCESS_KEY_ID'/
  s|^  password: null|  password: '$SMTP_PASSWORD'|
  s/^  tls: true/  tls: false/
}" config/production.yaml

# signup
sed -i "/^signup:/,/^[a-z_]/ {
  s/^  enabled: false/  enabled: true/
  s/^  limit: 10/  limit: -1/
  s/^  requires_email_verification: false/  requires_email_verification: true/
}" config/production.yaml

# object_storage (top-level keys)
sed -i "/^object_storage:/,/^[a-z_]/ {
  s/^  enabled: false/  enabled: true/
  s/^  endpoint: ''/  endpoint: 's3.${AWS::Region}.amazonaws.com'/
  s/^  region: 'us-east-1'/  region: '${AWS::Region}'/
  s/^    access_key_id: ''/    access_key_id: '$ACCESS_KEY_ID'/
  s|^    secret_access_key: ''|    secret_access_key: '$SECRET_ACCESS_KEY'|
}" config/production.yaml

# object_storage sub-sections. Each range runs from the section header to the
# next sibling key or the next top-level key, nested in the object_storage:
# block so names that appear elsewhere in the config
# (storage.streaming_playlists, transcoding.web_videos, etc.) aren't touched.
# Every section must be set: PeerTube exits at startup if a section's bucket
# doesn't exist, and the example config defaults them all to 'peertube'.
# staging holds resumable uploads; PeerTube writes them with a private ACL
# and they get no base_url, so they're never served through CloudFront.
for SECTION in streaming_playlists:streaming-playlists/ web_videos:web-videos/ \
               user_exports:user-exports/ original_video_files:original-video-files/ \
               captions:captions/ avatars:avatars/ thumbnails:thumbnails/ \
               storyboards:storyboards/ torrents:torrents/ uploads:uploads/ \
               staging:staging/ cache:cache/ redundancy:redundancy/; do
  NAME=$(echo $SECTION | cut -d: -f1)
  PREFIX=$(echo $SECTION | cut -d: -f2)
  sed -i -E "/^object_storage:/,/^[a-z_]/ {
    /^  $NAME:/,/^(  [a-z_]+:|[a-z_])/ {
      s/^(    bucket_name:) .*/\1 '${AssetsBucketName}'/
      s|^(    prefix:) .*|\1 '$PREFIX'|
      s|^(    base_url:) .*|\1 'https://${CloudFrontDistribution.DomainName}'|
    }
  }" config/production.yaml
done

if [ -n "${AdminEmail}" ]; then
    sed -i "/^admin:/,/^[a-z_]/ s/^  email: 'admin@${Hostname}'/  email: '${AdminEmail}'/" config/production.yaml
fi
sed -i "s/from_address: 'admin@${Hostname}'/from_address: 'no-reply@${Hostname}'/" config/production.yaml

# transcoding: enable 480p
sed -i "/^transcoding:/,/^[a-z_]/ s/^    480p: false/    480p: true/" config/production.yaml


cp /var/www/peertube/peertube-latest/support/nginx/peertube /etc/nginx/sites-available/peertube
rm -f /etc/nginx/sites-enabled/default
echo "server_names_hash_bucket_size 128;" >> /etc/nginx/sites-available/peertube
sed -i 's/${!WEBSERVER_HOST}/${Hostname}/g' /etc/nginx/sites-available/peertube
sed -i 's/${!PEERTUBE_HOST}/127.0.0.1:9000/g' /etc/nginx/sites-available/peertube
sed -i 's|/etc/letsencrypt/live/${Hostname}/fullchain.pem|/etc/ssl/certs/nginx-selfsigned.crt|g' /etc/nginx/sites-available/peertube
sed -i 's|/etc/letsencrypt/live/${Hostname}/privkey.pem|/etc/ssl/private/nginx-selfsigned.key|g' /etc/nginx/sites-available/peertube
sed -i 's|ssl_stapling|# ssl_stapling|g' /etc/nginx/sites-available/peertube
sed -i "/error_log/a\  location /elb-check { access_log off; return 200 'ok'; add_header Content-Type text/plain; }" /etc/nginx/sites-available/peertube
sed -i "/error_log/a\  real_ip_header X-Forwarded-For;\n  set_real_ip_from ${VpcCidr};" /etc/nginx/sites-available/peertube

ln -s /etc/nginx/sites-available/peertube /etc/nginx/sites-enabled/peertube

systemctl restart nginx

cp /var/www/peertube/peertube-latest/support/sysctl.d/30-peertube-tcp.conf /etc/sysctl.d/
sysctl -p /etc/sysctl.d/30-peertube-tcp.conf

cp /var/www/peertube/peertube-latest/support/systemd/peertube.service /etc/systemd/system/
sed -i 's|After=network.target postgresql.service redis-server.service|After=network.target|g' /etc/systemd/system/peertube.service

systemctl daemon-reload
systemctl enable peertube
systemctl start peertube

systemctl restart peertube

# Wait for PeerTube to finish its automatic DB migrations and answer its API,
# and signal CloudFormation with that result rather than systemctl's, so a
# crash-looping app (e.g. a misconfigured Redis host) fails the deploy instead
# of passing it and serving 502s. Major upgrades can take several minutes of
# migrations on large instances; the ASG timeout is raised to match.
success=1
for i in $(seq 1 120); do
    if curl -sf -o /dev/null http://127.0.0.1:9000/api/v1/config; then
        success=0
        break
    fi
    sleep 10
done

# PeerTube 8.3 requires a one-off manual migration script after the automatic
# migrations finish (fills the videoSearch table, migrates video infohashes).
# It is idempotent and records itself in application."manualMigrationScriptsRun",
# so it only runs on the first boot of 8.3+ against a given database.
if [ $success -eq 0 ]; then
    echo "${DbCluster.Endpoint.Address}:5432:peertube:peertube:$DB_PASSWORD" > /root/.pgpass
    chmod 600 /root/.pgpass
    PT83_DONE=$(psql -U peertube -h ${DbCluster.Endpoint.Address} -d peertube -tAc "SELECT 'peertube-8.3' = ANY(\"manualMigrationScriptsRun\") FROM application")
    rm /root/.pgpass
    if [ "$PT83_DONE" != "t" ]; then
        cd /var/www/peertube/peertube-latest
        sudo -u peertube NODE_CONFIG_DIR=/var/www/peertube/config NODE_ENV=production \
            node dist/scripts/migrations/peertube-8.3.js >> /var/log/peertube-manual-migrations.log 2>&1
        success=$?
        cd /var/www/peertube
    fi
fi

# Give root its password (see ROOT_PASSWORD_ACTION above). The password goes to
# reset-password on stdin and to curl from stdin, never on a command line, in
# the environment or in a log. reset-password exits 0 even when saving fails,
# so a root login through the local API is the check.
if [ "$ROOT_PASSWORD_ACTION" = "error" ]; then
    echo "ERROR: could not check the database for existing PeerTube users"
    success=1
elif [ $success -eq 0 ] && [ "$ROOT_PASSWORD_ACTION" = "set" ]; then
    cd /var/www/peertube/peertube-latest
    printf '%s\n' "$ROOT_PASSWORD" | sudo -u peertube NODE_CONFIG_DIR=/var/www/peertube/config NODE_ENV=production \
        node dist/scripts/reset-password.js -u root
    cd /var/www/peertube
    OAUTH_CLIENT=$(curl -sf -H "Host: ${Hostname}" http://127.0.0.1:9000/api/v1/oauth-clients/local)
    ROOT_LOGIN_STATUS=$(printf '%s' "$ROOT_PASSWORD" | curl -s -o /dev/null -w '%{http_code}' \
        -H "Host: ${Hostname}" \
        --data-urlencode "client_id=$(echo "$OAUTH_CLIENT" | jq -r .client_id)" \
        --data-urlencode "client_secret=$(echo "$OAUTH_CLIENT" | jq -r .client_secret)" \
        --data-urlencode grant_type=password \
        --data-urlencode username=root \
        --data-urlencode password@- \
        http://127.0.0.1:9000/api/v1/users/token)
    echo "root login check: HTTP $ROOT_LOGIN_STATUS"
    if [ "$ROOT_LOGIN_STATUS" != "200" ]; then
        success=1
    fi
fi

cfn-signal --exit-code $success --stack ${AWS::StackName} --resource Asg --region ${AWS::Region}
