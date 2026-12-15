"""Regression test for the production.yaml edits in user_data.sh.

user_data.sh builds config/production.yaml by sed-editing PeerTube's
config/production.yaml.example. When upstream reshapes that file, an edit can
silently match nothing (v8.3 added comment lines and `socket:` above
redis.hostname, which left Redis pointing at 127.0.0.1 and crash-looped
PeerTube behind a 502). This test runs the real sed block against the example
config of the PeerTube version pinned in the packer script and asserts every
value we set actually landed.
"""
import os
import re
import subprocess
import urllib.request

import pytest
import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
USER_DATA = os.path.join(REPO, "cdk", "peertube", "user_data.sh")
PACKER = os.path.join(REPO, "packer", "ubuntu_2404_appinstall.sh")

FAKE_ENV = {
    "APP_KEY": "test-app-key",
    "DB_PASSWORD": "test-db-password",
    "REDIS_ENDPOINT_ADDRESS": "redis.example.internal",
    "REDIS_ENDPOINT_PORT": "6380",
    "ACCESS_KEY_ID": "AKIATEST",
    "SMTP_PASSWORD": "test-smtp-password",
    "SECRET_ACCESS_KEY": "test-secret-access-key",
}
FAKE_CFN = {
    "AWS::Region": "us-west-2",
    "DbCluster.Endpoint.Address": "db.example.internal",
    "CloudFrontDistribution.DomainName": "d111.cloudfront.net",
    "AssetsBucketName": "test-assets-bucket",
    "Hostname": "peertube.example.com",
    "AdminEmail": "owner@example.com",
}


def pinned_version():
    with open(PACKER) as f:
        return re.search(r"^VERSION=(\S+)$", f.read(), re.M).group(1)


def config_edit_script():
    """The lines of user_data.sh between copying the example config and the
    nginx setup, with CloudFormation substitutions filled in and the AWS API
    lookups / file copies removed."""
    lines = open(USER_DATA).read().splitlines()
    start = next(i for i, l in enumerate(lines) if "production.yaml.example config/production.yaml" in l)
    end = next(i for i, l in enumerate(lines) if "support/nginx/peertube" in l)
    body = [l for l in lines[start + 1:end] if not l.startswith(("sudo -u", "REDIS_ENDPOINT_"))]
    script = "\n".join(body)
    for key, value in FAKE_CFN.items():
        script = script.replace("${" + key + "}", value)
    assert "${" not in script.replace("${!", ""), "unsubstituted CloudFormation variable in config block"
    return "set -e\n" + script + "\n"


@pytest.fixture(scope="module")
def rendered_config(tmp_path_factory):
    version = pinned_version()
    url = f"https://raw.githubusercontent.com/Chocobozzz/PeerTube/{version}/config/production.yaml.example"
    try:
        example = urllib.request.urlopen(url, timeout=30).read().decode()
    except OSError as e:
        pytest.skip(f"cannot fetch {url}: {e}")
    workdir = tmp_path_factory.mktemp("peertube")
    (workdir / "config").mkdir()
    (workdir / "config" / "production.yaml").write_text(example)
    subprocess.run(["bash", "-c", config_edit_script()], cwd=workdir, check=True,
                   env={**os.environ, **FAKE_ENV})
    return yaml.safe_load((workdir / "config" / "production.yaml").read_text())


def test_secrets(rendered_config):
    assert rendered_config["secrets"]["peertube"] == "test-app-key"


def test_webserver_hostname(rendered_config):
    assert rendered_config["webserver"]["hostname"] == "peertube.example.com"


def test_database(rendered_config):
    db = rendered_config["database"]
    assert db["hostname"] == "db.example.internal"
    assert db["name"] == "peertube"
    assert db["password"] == "test-db-password"


def test_redis(rendered_config):
    redis = rendered_config["redis"]
    assert redis["hostname"] == "redis.example.internal"
    assert redis["port"] == 6380


def test_smtp(rendered_config):
    smtp = rendered_config["smtp"]
    assert smtp["hostname"] == "email-smtp.us-west-2.amazonaws.com"
    assert smtp["port"] == 587
    assert smtp["username"] == "AKIATEST"
    assert smtp["password"] == "test-smtp-password"
    assert smtp["tls"] is False
    assert smtp["from_address"] == "no-reply@peertube.example.com"


def test_signup(rendered_config):
    signup = rendered_config["signup"]
    assert signup["enabled"] is True
    assert signup["limit"] == -1
    assert signup["requires_email_verification"] is True


def test_admin_email(rendered_config):
    assert rendered_config["admin"]["email"] == "owner@example.com"


def test_object_storage(rendered_config):
    s3 = rendered_config["object_storage"]
    assert s3["enabled"] is True
    assert s3["endpoint"] == "s3.us-west-2.amazonaws.com"
    assert s3["region"] == "us-west-2"
    assert s3["credentials"]["access_key_id"] == "AKIATEST"
    assert s3["credentials"]["secret_access_key"] == "test-secret-access-key"
    for section, prefix in [
        ("streaming_playlists", "streaming-playlists/"),
        ("web_videos", "web-videos/"),
        ("user_exports", "user-exports/"),
        ("original_video_files", "original-video-files/"),
        ("captions", "captions/"),
        # added in PeerTube 9.0
        ("avatars", "avatars/"),
        ("thumbnails", "thumbnails/"),
        ("storyboards", "storyboards/"),
        ("torrents", "torrents/"),
        ("uploads", "uploads/"),
        ("cache", "cache/"),
        ("redundancy", "redundancy/"),
    ]:
        assert s3[section]["bucket_name"] == "test-assets-bucket", section
        assert s3[section]["prefix"] == prefix, section
        assert s3[section]["base_url"] == "https://d111.cloudfront.net", section
    # resumable uploads: private objects, never served through CloudFront
    assert s3["staging"]["bucket_name"] == "test-assets-bucket"
    assert s3["staging"]["prefix"] == "staging/"
    assert "base_url" not in s3["staging"]


def test_no_object_storage_section_left_on_default_bucket(rendered_config):
    """PeerTube exits at startup if a section's bucket doesn't exist, so a
    section added upstream that we don't configure breaks the instance."""
    unconfigured = [
        name for name, section in rendered_config["object_storage"].items()
        if isinstance(section, dict) and "bucket_name" in section
        and section["bucket_name"] != "test-assets-bucket"
    ]
    assert unconfigured == []


def test_transcoding_480p(rendered_config):
    assert rendered_config["transcoding"]["resolutions"]["480p"] is True
