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
FAKE_DB_PASSWORD = "Fak3DbPassw0rdValue"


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


def test_user_data_never_reads_root_password():
    """user_data.sh doesn't handle the root password at all; the AMI's
    /root/peertube-root-password.sh reads it from the root-only file."""
    assert not any("root_password" in l or "ROOT_PASSWORD=" in l for l in code_lines(user_data()))


def test_helper_reads_root_password_only_into_pipes():
    """In the helper, root_password is only ever read by jq straight into a
    pipe, so it never appears in a process's argv or environment."""
    for line in code_lines(helper_script()):
        if "root_password" in line:
            assert re.search(r"jq -[rj] \.root_password /opt/oe/patterns/instance\.json (\||\\$)", line), line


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


# --- AMI helper: /root/peertube-root-password.sh ---------------------------

def helper_script():
    text = open(PACKER).read()
    return re.search(r"cat <<'EOF' > /root/peertube-root-password\.sh\n(.*?)\nEOF\n", text, re.S).group(1) + "\n"


def run_helper(tmp_path, args, stubs):
    """Run the helper with stub commands, the instance secrets in a temp dir
    and PeerTube's directory in a temp dir. Returns (returncode, stdout, calls)."""
    patterns = tmp_path / "patterns"
    patterns.mkdir(parents=True)
    (patterns / "secret.json").write_text(json.dumps({"username": "peertube", "password": FAKE_DB_PASSWORD}))
    (patterns / "instance.json").write_text(json.dumps({"root_password": FAKE_PASSWORD, "app_key": "k"}))
    www = tmp_path / "www"
    (www / "peertube-latest").mkdir(parents=True)
    script = helper_script().replace("/opt/oe/patterns", str(patterns)).replace("/var/www/peertube", str(www))
    (tmp_path / "helper.sh").write_text(script)
    bindir = make_stubs(tmp_path, stubs)
    result = subprocess.run(
        ["bash", str(tmp_path / "helper.sh"), *args],
        env={**os.environ, "PATH": f"{bindir}:{os.environ['PATH']}"},
        capture_output=True, text=True,
    )
    out = result.stdout + result.stderr
    assert FAKE_PASSWORD not in out and FAKE_DB_PASSWORD not in out
    recorded = calls(tmp_path)
    for c in recorded:
        for secret in (FAKE_PASSWORD, FAKE_DB_PASSWORD):
            assert secret not in "\n".join(c["argv"]), c["argv"]
            assert secret not in c["env"], c["argv"]
    return result.returncode, result.stdout, recorded


def psql_stub(tmp_path, body):
    # psql must get the DB password from a root-only PGPASSFILE, not argv/env
    return (
        f'[ -n "$PGPASSFILE" ] && stat -c %a "$PGPASSFILE" > {tmp_path}/calls/$n.pgpassmode\n'
        f'[ -n "$PGPASSFILE" ] && cat "$PGPASSFILE" > {tmp_path}/calls/$n.pgpass\n'
        + body
    )


def check(tmp_path, psql_body):
    rc, stdout, recorded = run_helper(tmp_path, ["check", "db.example.internal"],
                                      {"psql": psql_stub(tmp_path, psql_body)})
    for c in recorded:
        assert "-h" in c["argv"] and "db.example.internal" in c["argv"]
    for f in (tmp_path / "calls").glob("*.pgpassmode"):
        assert f.read_text().strip() == "600"
    for f in (tmp_path / "calls").glob("*.pgpass"):
        assert f.read_text() == f"db.example.internal:5432:peertube:peertube:{FAKE_DB_PASSWORD}\n"
    return rc, stdout.strip()


def test_check_new_database(tmp_path):
    # PeerTube hasn't created its tables yet
    assert check(tmp_path, 'echo f\n') == (0, "set")


def test_check_no_users(tmp_path):
    assert check(tmp_path, 'case "$*" in *to_regclass*) echo t;; *) echo f;; esac\n') == (0, "set")


def test_check_existing_database_keeps_password(tmp_path):
    """Stack updates and instance replacements reuse the database: the admin
    exists and keeps the password its owner may have changed."""
    assert check(tmp_path, 'echo t\n') == (0, "keep")


def test_check_fails_when_database_unreachable(tmp_path):
    assert check(tmp_path / "a", 'exit 2\n')[0] != 0
    assert check(tmp_path / "b", 'case "$*" in *to_regclass*) echo t;; *) exit 2;; esac\n')[0] != 0
    assert check(tmp_path / "c", 'echo garbage\n')[0] != 0


def set_password(tmp_path, token_status="200"):
    return run_helper(tmp_path, ["set", "peertube.example.com"], {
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


def test_set_root_password_via_stdin_and_verify_login(tmp_path):
    rc, stdout, recorded = set_password(tmp_path)
    assert rc == 0
    assert "root login check: HTTP 200" in stdout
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


def test_set_fails_when_root_login_fails(tmp_path):
    rc, _, _ = set_password(tmp_path, token_status="400")
    assert rc != 0


def test_helper_is_root_only():
    text = open(PACKER).read()
    assert "chmod 700 /root/peertube-root-password.sh" in text
    assert "chown root:root /root/peertube-root-password.sh" in text


# --- user_data.sh: calling the helper ---------------------------------------

def test_user_data_checks_before_starting_peertube():
    ud = user_data()
    check_at = ud.index("/root/peertube-root-password.sh check ${DbCluster.Endpoint.Address}")
    assert check_at < ud.index("systemctl start peertube")
    assert "|| ROOT_PASSWORD_ACTION=error" in ud[check_at:check_at + 200]


def run_user_data_set_block(tmp_path, action, helper_rc=0):
    script = block("# PeerTube is never given the real root password", "cfn-signal --exit-code")
    script = script.replace("${Hostname}", "peertube.example.com")
    assert "${" not in script
    (tmp_path / "calls").mkdir(parents=True)
    helper = tmp_path / "helper"
    helper.write_text(f'#!/bin/bash\necho "$@" >> {tmp_path}/calls/helper\nexit {helper_rc}\n')
    helper.chmod(0o755)
    script = script.replace("/root/peertube-root-password.sh", str(helper))
    result = subprocess.run(
        ["bash", "-c", f"success=0\nROOT_PASSWORD_ACTION={action}\n" + script + 'echo "success=$success"'],
        capture_output=True, text=True, check=True,
    )
    log = tmp_path / "calls" / "helper"
    return result.stdout, log.read_text() if log.exists() else ""


def test_user_data_sets_password_on_new_database(tmp_path):
    stdout, called = run_user_data_set_block(tmp_path, "set")
    assert "success=0" in stdout
    assert called == "set peertube.example.com\n"


def test_user_data_fails_signal_when_set_fails(tmp_path):
    stdout, _ = run_user_data_set_block(tmp_path, "set", helper_rc=1)
    assert "success=1" in stdout


def test_user_data_leaves_existing_admin_alone(tmp_path):
    stdout, called = run_user_data_set_block(tmp_path, "keep")
    assert "success=0" in stdout
    assert called == ""


def test_user_data_fails_signal_on_unknown_database_state(tmp_path):
    stdout, called = run_user_data_set_block(tmp_path, "error")
    assert "success=1" in stdout
    assert called == ""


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
