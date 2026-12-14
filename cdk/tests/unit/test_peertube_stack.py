import aws_cdk as core
import aws_cdk.assertions as assertions

from peertube.peertube_stack import PeertubeStack, NEXT_RELEASE_PREFIX


def synth():
    app = core.App()
    stack = PeertubeStack(app, "peertube")
    return assertions.Template.from_stack(stack)


def test_asg_signal_timeout_allows_for_migrations():
    template = synth()
    template.has_resource("AWS::AutoScaling::AutoScalingGroup", {
        "CreationPolicy": {"ResourceSignal": {"Timeout": "PT30M"}},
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
