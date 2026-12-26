"""Keep the PeerTube root password, and other instance secrets, out of world-
readable files and out of the logs that ship to CloudWatch.

Up to 3.2.0, user_data.sh wrote the root password into the systemd unit as
PT_INITIAL_ROOT_PASSWORD (mode 644, also shown by `systemctl show`), and
PeerTube logged it as "User password: <password>" when it created the admin.
That line reached peertube.log and syslog, both shipped to CloudWatch Logs.
"""
import json
import os
import re
import subprocess

import aws_cdk as core
import aws_cdk.assertions as assertions
import pytest

from peertube.peertube_stack import PeertubeStack

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
USER_DATA = os.path.join(REPO, "cdk", "peertube", "user_data.sh")
PACKER = os.path.join(REPO, "packer", "ubuntu_2404_appinstall.sh")

FAKE_PASSWORD = "Fak3RootPassw0rdValue"


def user_data():
    with open(USER_DATA) as f:
        return f.read()


def code_lines(text):
    """Non-comment lines of a shell script."""
    return [l for l in text.splitlines() if not l.lstrip().startswith("#")]


def block(start_marker, end_marker):
    """Lines of user_data.sh from the line containing start_marker up to (not
    including) the line containing end_marker."""
    lines = user_data().splitlines()
    start = next(i for i, l in enumerate(lines) if start_marker in l)
    end = next(i for i, l in enumerate(lines) if i > start and end_marker in l)
    return "\n".join(lines[start:end]) + "\n"


def make_stubs(tmp_path, stubs):
    """Write executable stub commands into tmp_path/bin; each records its argv
    and stdin under tmp_path/calls."""
    bindir = tmp_path / "bin"
    bindir.mkdir(parents=True)
    (tmp_path / "calls").mkdir()
    for name, body in stubs.items():
        stub = bindir / name
        stub.write_text(
            "#!/bin/bash\n"
            f'n=$(ls {tmp_path}/calls | wc -l)\n'
            f'printf "%s\\n" "{name}" "$@" > {tmp_path}/calls/$n.argv\n'
            f'env > {tmp_path}/calls/$n.env\n'
            + body
        )
        stub.chmod(0o755)
    return bindir


def calls(tmp_path):
    out = []
    for p in sorted((tmp_path / "calls").glob("*.argv"), key=lambda p: int(p.stem)):
        stdin = tmp_path / "calls" / (p.stem + ".stdin")
        out.append({
            "argv": p.read_text().splitlines(),
            "env": (tmp_path / "calls" / (p.stem + ".env")).read_text(),
            "stdin": stdin.read_text() if stdin.exists() else "",
        })
    return out


# --- user_data.sh: systemd unit ---------------------------------------------

def test_root_password_not_in_systemd_unit():
    """Nothing puts the password into the (mode 644) unit file or the service
    environment; PeerTube is never given PT_INITIAL_ROOT_PASSWORD."""
    assert not any("PT_INITIAL_ROOT_PASSWORD" in l for l in code_lines(user_data()))
    for line in code_lines(user_data()):
        if "peertube.service" in line:
            assert "PASSWORD" not in line, line


def test_root_password_only_reaches_commands_on_stdin():
    """$ROOT_PASSWORD is only ever printf'd into a pipe (printf is a bash
    builtin, so the value never appears in a process's argv or environment)."""
    for line in code_lines(user_data()):
        if re.search(r"\$\{?ROOT_PASSWORD\b", line):
            if line.startswith("ROOT_PASSWORD=$(cat /opt/oe/patterns/instance.json"):
                continue
            assert re.search(r"""printf '%s(\\n)?' "\$ROOT_PASSWORD" \|""", line), line


def test_no_shell_tracing():
    assert not re.search(r"^\s*set\s+-[a-z]*x", user_data(), re.M)
    assert "bash -x" not in user_data()


# --- user_data.sh: secret file permissions ----------------------------------

def test_secret_files_are_written_root_only(tmp_path):
    """secret.json and instance.json are created under umask 077 (mode 600),
    and the umask is restored before anything else is written."""
    script = block("# secretsmanager", 'echo "${DbCluster.Endpoint.Address}:5432')
    script = script.replace("/opt/oe/patterns", str(tmp_path / "patterns"))
    script = script.replace("${DbSecretArn}", "arn:aws:secretsmanager:us-east-1:1:secret:db")
    script = script.replace("${InstanceSecretName}", "stack/instance/credentials")
    script = script.replace("${AWS::Region}", "us-east-1")
    script = script.replace("/root/check-secrets.py", "true")
    assert "${" not in script
    bindir = make_stubs(tmp_path, {
        "aws": 'echo \'"{\\"password\\": \\"x\\", \\"root_password\\": \\"y\\"}"\'\n',
    })
    (tmp_path / "patterns").mkdir()
    result = subprocess.run(
        ["bash", "-c", "umask 022\n" + script + "touch " + str(tmp_path / "after") + "\n"],
        env={**os.environ, "PATH": f"{bindir}:{os.environ['PATH']}"},
        capture_output=True, text=True,
    )
    assert result.returncode == 0, result.stderr
    for name in ("secret.json", "instance.json"):
        assert oct((tmp_path / "patterns" / name).stat().st_mode & 0o777) == "0o600", name
    assert oct((tmp_path / "after").stat().st_mode & 0o777) == "0o644"


# --- user_data.sh: does root need its password set? -------------------------

def root_password_action(tmp_path, psql_body):
    script = block("ROOT_PASSWORD_ACTION=error", 'echo "root password action')
    script = script.replace("${DbCluster.Endpoint.Address}", "db.example.internal")
    assert "${" not in script
    bindir = make_stubs(tmp_path, {"psql": psql_body})
    result = subprocess.run(
        ["bash", "-c", script + 'echo "$ROOT_PASSWORD_ACTION"'],
        env={**os.environ, "PATH": f"{bindir}:{os.environ['PATH']}"},
        capture_output=True, text=True, check=True,
    )
    return result.stdout.strip()


def test_root_password_set_on_new_database(tmp_path):
    # PeerTube hasn't created its tables yet
    assert root_password_action(tmp_path, 'echo f\n') == "set"


def test_root_password_set_when_no_users(tmp_path):
    assert root_password_action(tmp_path, 'case "$*" in *to_regclass*) echo t;; *) echo f;; esac\n') == "set"


def test_root_password_kept_on_existing_database(tmp_path):
    """Stack updates and instance replacements reuse the database: the admin
    exists and keeps the password its owner may have changed."""
    assert root_password_action(tmp_path, 'echo t\n') == "keep"


def test_root_password_error_when_database_unreachable(tmp_path):
    assert root_password_action(tmp_path / "a", 'exit 2\n') == "error"
    assert root_password_action(tmp_path / "b", 'case "$*" in *to_regclass*) echo t;; *) exit 2;; esac\n') == "error"


# --- user_data.sh: setting root's password ------------------------------------

def run_set_root_password(tmp_path, action, token_status="200"):
    script = block("# Give root its password", "cfn-signal --exit-code")
    script = script.replace("${Hostname}", "peertube.example.com")
    assert "${" not in script
    bindir = make_stubs(tmp_path, {
        # record stdin for sudo/curl; curl answers like the local PeerTube API
        "sudo": f'cat > {tmp_path}/calls/$n.stdin\n',
        "curl": (
            f'cat > {tmp_path}/calls/$n.stdin\n'
            'case "$*" in\n'
            '  *oauth-clients/local*) echo \'{"client_id": "cid", "client_secret": "csecret"}\';;\n'
            f'  *users/token*) echo -n {token_status};;\n'
            'esac\n'
        ),
    })
    workdir = tmp_path / "www"
    (workdir / "peertube-latest").mkdir(parents=True)
    script = script.replace("/var/www/peertube", str(workdir))
    result = subprocess.run(
        # a plain (unexported) shell variable, as in user_data.sh
        ["bash", "-c", f"success=0\nROOT_PASSWORD={FAKE_PASSWORD}\nROOT_PASSWORD_ACTION={action}\n"
         + script + 'echo "success=$success"'],
        env={**os.environ, "PATH": f"{bindir}:{os.environ['PATH']}"},
        capture_output=True, text=True, check=True,
    )
    assert FAKE_PASSWORD not in result.stdout + result.stderr
    return result.stdout, calls(tmp_path)


def test_set_root_password_via_stdin_and_verify_login(tmp_path):
    stdout, recorded = run_set_root_password(tmp_path, "set")
    assert "success=0" in stdout
    sudo = [c for c in recorded if c["argv"][0] == "sudo"]
    assert len(sudo) == 1
    assert "dist/scripts/reset-password.js" in sudo[0]["argv"]
    assert sudo[0]["argv"][-2:] == ["-u", "root"]
    assert sudo[0]["stdin"] == FAKE_PASSWORD + "\n"
    token = [c for c in recorded if any("users/token" in a for a in c["argv"])]
    assert len(token) == 1
    assert "password@-" in token[0]["argv"]
    assert token[0]["stdin"] == FAKE_PASSWORD
    assert "Host: peertube.example.com" in token[0]["argv"]
    for c in recorded:
        assert FAKE_PASSWORD not in "\n".join(c["argv"]), c["argv"]
        assert FAKE_PASSWORD not in c["env"], c["argv"]


def test_failed_root_login_fails_the_signal(tmp_path):
    stdout, _ = run_set_root_password(tmp_path, "set", token_status="400")
    assert "success=1" in stdout


def test_existing_admin_password_untouched(tmp_path):
    stdout, recorded = run_set_root_password(tmp_path, "keep")
    assert "success=0" in stdout
    assert recorded == []


def test_unknown_database_state_fails_the_signal(tmp_path):
    stdout, recorded = run_set_root_password(tmp_path, "error")
    assert "success=1" in stdout
    assert recorded == []


# --- CloudWatch agent config (packer) ---------------------------------------

def agent_config():
    text = open(PACKER).read()
    body = re.search(
        r"cat <<EOF > /opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json\n(.*?)\nEOF\n",
        text, re.S).group(1)
    return json.loads(body.replace("\\${", "${"))


def collected_files():
    return {e["file_path"]: e for e in agent_config()["logs"]["logs_collected"]["files"]["collect_list"]}


# A PeerTube log line as it appears in peertube.log (JSON) and in syslog (console format)
PEERTUBE_LOG_LINES = [
    json.dumps({"level": "info", "message": f"User password: {FAKE_PASSWORD}",
                "label": "peertube.example.com:443", "timestamp": "2026-12-25T00:00:00.000Z"}),
    f"Dec 25 00:00:00 ip-10-0-0-1 peertube[1234]: [peertube.example.com:443] "
    f"2026-12-25 00:00:00.000 \x1b[32minfo\x1b[39m: User password: {FAKE_PASSWORD}",
]


@pytest.mark.parametrize("path", [
    "/var/www/peertube/storage/logs/peertube.log",
    "/var/log/syslog",
])
def test_password_log_line_excluded_from_cloudwatch(path):
    entry = collected_files()[path]
    excludes = [f["expression"] for f in entry.get("filters", []) if f["type"] == "exclude"]
    assert excludes, path
    for line in PEERTUBE_LOG_LINES:
        assert any(re.search(expr, line) for expr in excludes), (path, line)
    # ordinary lines still ship
    assert not any(re.search(expr, "info: Creating the administrator.") for expr in excludes)


def test_journal_not_shipped():
    """The journal (which also holds PeerTube's console output) stays local."""
    logs = agent_config()["logs"]["logs_collected"]
    assert set(logs) == {"files"}
    assert not any("journal" in p for p in collected_files())


# --- synthesized template ---------------------------------------------------

def synth():
    app = core.App()
    stack = PeertubeStack(app, "peertube")
    return assertions.Template.from_stack(stack)


def launch_template_user_data(template):
    (lt,) = template.find_resources("AWS::EC2::LaunchTemplate").values()
    sub = lt["Properties"]["LaunchTemplateData"]["UserData"]["Fn::Base64"]["Fn::Sub"]
    return sub[0] if isinstance(sub, list) else sub


def test_template_user_data_waits_for_redis_endpoint():
    ud = launch_template_user_data(synth())
    assert "# REDIS_ENDPOINT_WAIT" not in ud
    assert "describe-cache-clusters" in ud
    assert "--cache-cluster-id ${RedisCluster}" in ud
    assert "RedisEndpoint" not in ud.replace("# Looked up at boot", "")
    assert not any("PT_INITIAL_ROOT_PASSWORD" in l for l in code_lines(ud))


def test_instance_role_can_describe_its_redis_cluster():
    template = synth()
    template.has_resource_properties("AWS::IAM::Role", {
        "Policies": assertions.Match.array_with([
            assertions.Match.object_like({"PolicyName": "AllowDescribeRedisCluster"})
        ])
    })


def test_log_group_retention():
    """System logs (cloud-init, syslog, auth.log) keep 90 days; app logs 2 years."""
    template = synth()
    groups = template.find_resources("AWS::Logs::LogGroup")
    assert groups["AsgSystemLogGroup"]["Properties"]["RetentionInDays"] == 90
    assert groups["AsgAppLogGroup"]["Properties"]["RetentionInDays"] == 731
