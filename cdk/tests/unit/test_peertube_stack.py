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
