import aws_cdk as core
import aws_cdk.assertions as assertions

from peertube.peertube_stack import PeertubeStack, NEXT_RELEASE_PREFIX


def synth():
    app = core.App()
    stack = PeertubeStack(app, "peertube")
    return assertions.Template.from_stack(stack)


def test_asg_signal_timeout_allows_for_migrations_and_redis_wait():
    """30 minutes for upgrade migrations plus 5 for the Redis endpoint wait."""
    template = synth()
    template.has_resource("AWS::AutoScaling::AutoScalingGroup", {
        "CreationPolicy": {"ResourceSignal": {"Timeout": "PT35M"}},
    })


def test_versioned_ami_parameter():
    template = synth()
    template.has_parameter(f"AsgAmiId{NEXT_RELEASE_PREFIX}", {})


def test_root_volume_mapping_targets_debian_root_device():
    """The Debian 13 AMI's root device is /dev/xvda. A mapping for any other
    name (cdk-common defaults to Ubuntu's /dev/sda1) adds a spare 100 GiB
    volume and leaves the root filesystem at the AMI's 8 GiB."""
    template = synth()
    template.has_resource_properties("AWS::EC2::LaunchTemplate", {
        "LaunchTemplateData": assertions.Match.object_like({
            "BlockDeviceMappings": [{
                "DeviceName": "/dev/xvda",
                "Ebs": assertions.Match.object_like({"VolumeSize": 100}),
            }]
        })
    })


def test_aurora_postgresql_engine_version():
    template = synth()
    template.has_resource_properties("AWS::RDS::DBCluster", {
        "Engine": "aurora-postgresql",
        "EngineVersion": "15.19",
    })


def test_instance_user_can_list_multipart_uploads():
    """PeerTube 9 aborts abandoned staging multipart uploads; without
    s3:ListBucketMultipartUploads their parts pile up in the bucket."""
    template = synth()
    template.has_resource_properties("AWS::IAM::User", {
        "Policies": assertions.Match.array_with([
            assertions.Match.object_like({
                "PolicyDocument": {
                    "Statement": assertions.Match.array_with([
                        assertions.Match.object_like({
                            "Action": "s3:ListBucketMultipartUploads",
                            "Effect": "Allow",
                        })
                    ])
                }
            })
        ])
    })


# EC2 rejects user data over 16384 bytes (raw, after CloudFormation resolves
# Fn::Sub). Resolving grows it: 3.2.0's 12831-byte template string became
# 13748 bytes on a stack named oe-patterns-peertube-dylan, and stack, bucket,
# cluster and log group names are longer for longer stack names (up to 128
# characters). Keep 3 KB of headroom for that.
EC2_USER_DATA_LIMIT = 16384
USER_DATA_SUBSTITUTION_HEADROOM = 3072


def test_user_data_fits_ec2_limit():
    template = synth()
    (lt,) = template.find_resources("AWS::EC2::LaunchTemplate").values()
    sub = lt["Properties"]["LaunchTemplateData"]["UserData"]["Fn::Base64"]["Fn::Sub"]
    body = sub[0] if isinstance(sub, list) else sub
    assert len(body.encode()) <= EC2_USER_DATA_LIMIT - USER_DATA_SUBSTITUTION_HEADROOM


def test_strip_comment_lines_keeps_code_shebang_and_substitutions():
    from peertube.peertube_stack import strip_comment_lines
    script = (
        "#!/bin/bash\n"
        "# a comment\n"
        "    # an indented comment\n"
        "# access key serial: ${SesInstanceUserAccessKeySerial}\n"
        "echo 'not # a comment'  # trailing comment stays\n"
        "sed -i 's/#x/y/' f\n"
    )
    assert strip_comment_lines(script) == (
        "#!/bin/bash\n"
        "# access key serial: ${SesInstanceUserAccessKeySerial}\n"
        "echo 'not # a comment'  # trailing comment stays\n"
        "sed -i 's/#x/y/' f\n"
    )


def test_strip_comment_lines_refuses_heredocs():
    import pytest
    from peertube.peertube_stack import strip_comment_lines
    for heredoc in ("cat <<EOF > f\n# kept?\nEOF\n", "cat <<'EOF' > f\nx\nEOF\n", "cat <<-END\nx\nEND\n"):
        with pytest.raises(ValueError):
            strip_comment_lines(heredoc)
    # a here-string is not a heredoc
    assert strip_comment_lines('read -r a <<< "$(echo x)"\n') == 'read -r a <<< "$(echo x)"\n'


def test_template_keeps_reprovision_trigger_comment():
    template = synth()
    (lt,) = template.find_resources("AWS::EC2::LaunchTemplate").values()
    sub = lt["Properties"]["LaunchTemplateData"]["UserData"]["Fn::Base64"]["Fn::Sub"]
    body = sub[0] if isinstance(sub, list) else sub
    assert "# access key serial: ${SesInstanceUserAccessKeySerial}" in body
