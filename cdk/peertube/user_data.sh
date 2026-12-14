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

echo "${DbCluster.Endpoint.Address}:5432:peertube:peertube:$DB_PASSWORD" > /root/.pgpass
chmod 600 /root/.pgpass
psql -U peertube -h ${DbCluster.Endpoint.Address} -d peertube -c "CREATE EXTENSION IF NOT EXISTS pg_trgm"
psql -U peertube -h ${DbCluster.Endpoint.Address} -d peertube -c "CREATE EXTENSION IF NOT EXISTS unaccent"
rm /root/.pgpass

mkdir -p /data/storage
chown peertube:peertube /data/storage
cd /var/www/peertube
ln -s /data/storage storage

mkdir -p /data/config
chown peertube:peertube /data/config
chmod 750 /data/config
ln -s /data/config config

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

# redis
# Fn::GetAtt RedisCluster.RedisEndpoint.{Address,Port} resolves to an empty
# string here because NumCacheNodes is a parameter Ref rather than a literal
# 1, so look the endpoint up at boot via the API instead.
REDIS_ENDPOINT_ADDRESS=$(aws elasticache describe-cache-clusters --cache-cluster-id ${RedisCluster} --show-cache-node-info --query "CacheClusters[0].CacheNodes[0].Endpoint.Address" --output text)
REDIS_ENDPOINT_PORT=$(aws elasticache describe-cache-clusters --cache-cluster-id ${RedisCluster} --show-cache-node-info --query "CacheClusters[0].CacheNodes[0].Endpoint.Port" --output text)
sed -i "/^redis:/,/^[a-z_]/ {
  s/^  hostname: '127.0.0.1'/  hostname: '$REDIS_ENDPOINT_ADDRESS'/
  s/^  port: 6379/  port: $REDIS_ENDPOINT_PORT/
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

# object_storage sub-sections — nested address ranges scoped to the
# object_storage: block so sub-section names that appear elsewhere in the
# config (storage.streaming_playlists, transcoding.web_videos, email.subject.prefix, etc.)
# are not touched.
sed -i "/^object_storage:/,/^log:/ {
  /^  streaming_playlists:/,/^  web_videos:/ {
    s/bucket_name: .*/bucket_name: '${AssetsBucketName}'/
    s|prefix: .*|prefix: 'streaming-playlists/'|
    s|base_url: .*|base_url: 'https://${CloudFrontDistribution.DomainName}'|
  }
  /^  web_videos:/,/^  user_exports:/ {
    s/bucket_name: .*/bucket_name: '${AssetsBucketName}'/
    s|prefix: .*|prefix: 'web-videos/'|
    s|base_url: .*|base_url: 'https://${CloudFrontDistribution.DomainName}'|
  }
  /^  user_exports:/,/^  original_video_files:/ {
    s/bucket_name: .*/bucket_name: '${AssetsBucketName}'/
    s|prefix: .*|prefix: 'user-exports/'|
    s|base_url: .*|base_url: 'https://${CloudFrontDistribution.DomainName}'|
  }
  /^  original_video_files:/,/^  captions:/ {
    s/bucket_name: .*/bucket_name: '${AssetsBucketName}'/
    s|prefix: .*|prefix: 'original-video-files/'|
    s|base_url: .*|base_url: 'https://${CloudFrontDistribution.DomainName}'|
  }
  /^  captions:/,/^log:/ {
    s/bucket_name: .*/bucket_name: '${AssetsBucketName}'/
    s|prefix: .*|prefix: 'captions/'|
    s|base_url: .*|base_url: 'https://${CloudFrontDistribution.DomainName}'|
  }
}" config/production.yaml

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
sed -i "/Environment=NODE_CONFIG_DIR=\/var\/www\/peertube\/config/a Environment=PT_INITIAL_ROOT_PASSWORD=$ROOT_PASSWORD" /etc/systemd/system/peertube.service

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

cfn-signal --exit-code $success --stack ${AWS::StackName} --resource Asg --region ${AWS::Region}
