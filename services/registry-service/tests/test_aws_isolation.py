"""Proof that no test can reach a real bucket, even on a laptop with ~/.aws.

Two layers, both autouse in conftest.py:
- aws_env: no credentials or config are found (no ~/.aws, no env keys, no metadata).
- no_real_aws: even when credentials ARE found, botocore's HTTP send raises.

These tests write fake credential files under tmp_path. They never read the real ~/.aws.
"""

import boto3
import pytest

from config import get_settings
from routers import plots
from test_plot_photo import KEY, stored, upload

FAKE_KEY = "AKIAFAKELAPTOPKEY000"


def write_fake_aws_dir(home) -> None:
    aws = home / ".aws"
    aws.mkdir(parents=True)
    (aws / "credentials").write_text(
        f"[default]\naws_access_key_id = {FAKE_KEY}\naws_secret_access_key = fake-secret\n"
    )
    (aws / "config").write_text("[default]\nregion = us-east-1\n")


def test_aws_env_hides_a_laptop_aws_dir(tmp_path, monkeypatch):
    # Like a developer laptop: ~/.aws/credentials exists under HOME.
    write_fake_aws_dir(tmp_path)
    monkeypatch.setenv("HOME", str(tmp_path))
    assert boto3.Session().get_credentials() is None
    # Control: without aws_env's two overrides, boto3 does find the file under HOME,
    # so the None above is aws_env's doing.
    with monkeypatch.context() as m:
        m.delenv("AWS_SHARED_CREDENTIALS_FILE")
        m.delenv("AWS_CONFIG_FILE")
        assert boto3.Session().get_credentials().access_key == FAKE_KEY


def test_send_is_blocked_even_when_credentials_are_found(tmp_path, monkeypatch, no_real_aws):
    # Point boto3 straight at a credentials file, as if aws_env had failed.
    write_fake_aws_dir(tmp_path)
    monkeypatch.setenv("AWS_SHARED_CREDENTIALS_FILE", str(tmp_path / ".aws" / "credentials"))
    assert boto3.Session().get_credentials().access_key == FAKE_KEY

    client = plots._s3_client(get_settings())
    with pytest.raises(AssertionError, match="tests must not send real AWS requests"):
        client.put_object(Bucket="test-bucket", Key="probe", Body=b"x", ContentType="image/png")
    assert no_real_aws == ["https://test-bucket.s3.amazonaws.com/probe"]


def test_the_app_without_moto_cannot_upload(client, db_file, monkeypatch, no_real_aws):
    # Credentials in the environment, no moto: the request is built, signed, and stopped.
    monkeypatch.setenv("AWS_ACCESS_KEY_ID", FAKE_KEY)
    monkeypatch.setenv("AWS_SECRET_ACCESS_KEY", "fake-secret")
    with pytest.raises(AssertionError, match="tests must not send real AWS requests"):
        upload(client)
    assert no_real_aws == [f"https://test-bucket.s3.amazonaws.com/{KEY}"]
    assert stored(db_file) == []
