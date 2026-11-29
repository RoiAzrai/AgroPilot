"""POST and GET /v1/plots/{id}/photo against a fake S3 (moto), with no AWS account.

moto answers inside botocore, so the code under test runs unchanged: the real
routers.plots._s3_client builds a real boto3 client for each request. Settings are read
once at app startup (AWS_S3_BUCKET / AWS_REGION come from conftest.aws_env), and the
client is created per request, so the mock only has to be active during the request.

Failures that a fake bucket cannot produce (S3 unreachable, a read timeout, a denied
request) are raised from botocore's before-send event on the real client: the same
trick as the dead-database tests, one layer down.
"""

import logging
import os
import sqlite3
from contextlib import contextmanager
from pathlib import Path
from unittest import mock

import boto3
import pytest
from botocore.exceptions import ClientError, EndpointConnectionError, ReadTimeoutError
from fastapi.testclient import TestClient
from moto import mock_aws

from conftest import assert_problem, sqlite_url
from main import app
from routers import plots
from test_plots import NORTH_BLOCK

FARM = "b7e2c0a0-3c1d-4f0a-9a11-0c5d2e6f1001"  # North block's farm
KEY = f"{FARM}/{NORTH_BLOCK}/photo"
UNKNOWN_PLOT = "00000000-0000-4000-8000-000000000000"
PNG = b"\x89PNG\r\n\x1a\n" + b"\x00" * 32
JPEG = b"\xff\xd8\xff\xe0" + b"\x00" * 32


def access_denied(operation: str) -> ClientError:
    # What real S3 answers without s3:ListBucket, also for a missing object.
    return ClientError({"Error": {"Code": "AccessDenied", "Message": "Access Denied"}}, operation)


class FakeS3:
    """A moto bucket, plus a spy on routers.plots._s3_client.

    `fail(operation, exc)` makes every later call of that S3 operation raise exc;
    `before(operation, fn)` runs fn just before the call is made."""

    def __init__(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self.bucket = os.environ["AWS_S3_BUCKET"]
        self.region = os.environ["AWS_REGION"]
        self.inspect = boto3.client("s3", region_name=self.region)
        self.inspect.create_bucket(Bucket=self.bucket)
        self.clients_created = 0
        self.attempts: list[str] = []
        self._failures: dict[str, Exception] = {}
        self._before: dict[str, object] = {}
        real = plots._s3_client

        def make_client(settings):
            self.clients_created += 1
            client = real(settings)
            client.meta.events.register("before-call.s3", self._before_call)
            client.meta.events.register("before-send.s3", self._before_send)
            return client

        monkeypatch.setattr(plots, "_s3_client", make_client)

    def _before_call(self, model, **kwargs) -> None:
        hook = self._before.get(model.name)
        if hook:
            hook()

    def _before_send(self, event_name: str, **kwargs) -> None:
        name = event_name.rsplit(".", 1)[-1]  # before-send.s3.PutObject -> PutObject
        self.attempts.append(name)
        if name in self._failures:
            raise self._failures[name]

    def fail(self, operation: str, exc: Exception) -> None:
        self._failures[operation] = exc

    def before(self, operation: str, fn) -> None:
        self._before[operation] = fn

    def objects(self) -> dict[str, tuple[bytes, str]]:
        listing = self.inspect.list_objects_v2(Bucket=self.bucket)
        result = {}
        for item in listing.get("Contents", []):
            obj = self.inspect.get_object(Bucket=self.bucket, Key=item["Key"])
            result[item["Key"]] = (obj["Body"].read(), obj["ContentType"])
        return result

    def delete(self, key: str) -> None:
        self.inspect.delete_object(Bucket=self.bucket, Key=key)

    @contextmanager
    def without_credentials(self):
        """No credentials anywhere, and no session that cached them earlier."""
        with mock.patch.dict(os.environ):
            for key in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN"):
                os.environ.pop(key, None)
            with mock.patch.object(boto3, "DEFAULT_SESSION", None):
                yield


@pytest.fixture
def s3(monkeypatch, no_real_aws) -> FakeS3:
    with mock_aws():
        yield FakeS3(monkeypatch)
    # moto answered every call: nothing reached the network guard.
    assert no_real_aws == []


def upload(client: TestClient, plot_id: str = NORTH_BLOCK, data: bytes = PNG, content_type="image/png"):
    return client.post(
        f"/v1/plots/{plot_id}/photo", files={"file": ("photo", data, content_type)}
    )


def stored(db_file: Path) -> list[tuple]:
    con = sqlite3.connect(db_file)
    try:
        return con.execute("SELECT plot_id, key, content_type FROM plot_photos").fetchall()
    finally:
        con.close()


# --- POST /v1/plots/{id}/photo -------------------------------------------------------


@pytest.mark.parametrize("content_type", ["image/jpeg", "image/png", "image/webp"])
def test_upload_returns_201_and_stores_key(client, db_file, s3, content_type):
    response = upload(client, content_type=content_type)
    assert response.status_code == 201
    assert response.json() == {"plot_id": NORTH_BLOCK, "key": KEY, "content_type": content_type}
    # The object in the bucket: the exact bytes, under the key, with the content type.
    assert s3.objects() == {KEY: (PNG, content_type)}
    assert stored(db_file) == [(NORTH_BLOCK, KEY, content_type)]
    assert s3.clients_created == 1


def test_reupload_overwrites(client, db_file, s3):
    assert upload(client).status_code == 201
    response = upload(client, data=JPEG, content_type="image/jpeg")
    assert response.status_code == 201
    assert response.json() == {"plot_id": NORTH_BLOCK, "key": KEY, "content_type": "image/jpeg"}
    assert s3.objects() == {KEY: (JPEG, "image/jpeg")}
    assert stored(db_file) == [(NORTH_BLOCK, KEY, "image/jpeg")]


def test_upload_of_exactly_5_mb_is_accepted(client, db_file, s3):
    data = b"x" * plots.MAX_PHOTO_BYTES
    response = upload(client, data=data)
    assert response.status_code == 201
    assert s3.objects()[KEY] == (data, "image/png")
    assert stored(db_file) == [(NORTH_BLOCK, KEY, "image/png")]


@pytest.mark.parametrize("plot_id", [UNKNOWN_PLOT, "not-a-uuid"])
def test_upload_to_unknown_plot_is_404(client, db_file, s3, plot_id):
    body = assert_problem(upload(client, plot_id=plot_id), 404, "NOT_FOUND")
    assert body["detail"] == "Plot not found"
    assert s3.clients_created == 0
    assert s3.objects() == {}
    assert stored(db_file) == []


@pytest.mark.parametrize(
    ("data", "content_type", "detail"),
    [
        (b"", "image/png", "Photo is empty"),
        (PNG, "text/plain", "Photo must be image/jpeg, image/png or image/webp"),
        (PNG, "image/gif", "Photo must be image/jpeg, image/png or image/webp"),
        (b"x" * (plots.MAX_PHOTO_BYTES + 1), "image/png", "Photo is larger than 5 MB"),
    ],
    ids=["empty", "text", "gif", "too-big"],
)
def test_invalid_photo_is_422_without_calling_s3(client, db_file, s3, data, content_type, detail):
    body = assert_problem(upload(client, data=data, content_type=content_type), 422, "VALIDATION")
    assert body["detail"] == detail
    assert s3.clients_created == 0
    assert s3.objects() == {}
    assert stored(db_file) == []


def test_missing_file_field_is_422(client, s3):
    response = client.post(f"/v1/plots/{NORTH_BLOCK}/photo", files={"other": ("x", PNG, "image/png")})
    body = assert_problem(response, 422, "VALIDATION")
    assert "file" in body["detail"]
    assert s3.clients_created == 0
    assert s3.objects() == {}


@pytest.mark.parametrize("failure", ["access-denied", "no-credentials", "s3-down", "read-timeout"])
def test_s3_failure_on_upload_is_503_and_keeps_stored_key(client, db_file, s3, caplog, failure):
    assert upload(client).status_code == 201
    errors = {
        "access-denied": (access_denied("PutObject"), "ClientError"),
        "s3-down": (EndpointConnectionError(endpoint_url="https://s3"), "EndpointConnectionError"),
        "read-timeout": (ReadTimeoutError(endpoint_url="https://s3"), "ReadTimeoutError"),
    }
    with caplog.at_level(logging.WARNING, logger="routers.plots"):
        if failure == "no-credentials":
            with s3.without_credentials():
                response = upload(client, data=JPEG, content_type="image/jpeg")
            logged = "NoCredentialsError"
        else:
            error, logged = errors[failure]
            s3.fail("PutObject", error)
            response = upload(client, data=JPEG, content_type="image/jpeg")
    body = assert_problem(response, 503, "UNAVAILABLE")
    assert body["detail"] == "Photo storage unavailable"
    assert response.headers["retry-after"] == "5"
    # The first photo is still the stored one, in the database and in the bucket.
    assert stored(db_file) == [(NORTH_BLOCK, KEY, "image/png")]
    assert s3.objects() == {KEY: (PNG, "image/png")}
    assert "S3 upload failed" in caplog.text
    assert logged in caplog.text
    assert "https://s3" not in body["detail"]


def test_s3_down_is_retried_before_503(client, s3):
    s3.fail("PutObject", EndpointConnectionError(endpoint_url="https://s3"))
    assert_problem(upload(client), 503, "UNAVAILABLE")
    # S3_MAX_ATTEMPTS defaults to 3: botocore tried more than once before giving up.
    assert s3.attempts.count("PutObject") > 1


@pytest.mark.parametrize("failure", ["no-credentials", "s3-down"])
def test_s3_failure_on_first_upload_stores_nothing(client, db_file, s3, failure):
    if failure == "no-credentials":
        with s3.without_credentials():
            response = upload(client)
    else:
        s3.fail("PutObject", EndpointConnectionError(endpoint_url="https://s3"))
        response = upload(client)
    assert_problem(response, 503, "UNAVAILABLE")
    assert stored(db_file) == []
    assert s3.objects() == {}


def test_plot_deleted_during_upload_is_404_and_leaves_the_object(client, db_file, s3):
    def delete_plot() -> None:
        con = sqlite3.connect(db_file)
        con.execute("DELETE FROM plots WHERE id = ?", (NORTH_BLOCK,))
        con.commit()
        con.close()

    s3.before("PutObject", delete_plot)
    body = assert_problem(upload(client), 404, "NOT_FOUND")
    assert body["detail"] == "Plot not found"
    assert stored(db_file) == []
    # The upload itself succeeded, so the object is orphaned in the bucket.
    assert s3.objects() == {KEY: (PNG, "image/png")}


def test_other_integrity_error_on_upload_is_not_404(db_file, s3):
    with TestClient(app, raise_server_exceptions=False) as client:
        # After startup, which creates plot_photos: an IntegrityError that is not a FK.
        con = sqlite3.connect(db_file)
        con.execute(
            "CREATE TRIGGER refuse_photo BEFORE INSERT ON plot_photos"
            " BEGIN SELECT RAISE(ABORT, 'refused'); END"
        )
        con.commit()
        con.close()
        response = upload(client)
    assert_problem(response, 500, "UNAVAILABLE")
    assert stored(db_file) == []


# --- GET /v1/plots/{id}/photo --------------------------------------------------------


def test_get_returns_the_photo(client, s3):
    upload(client, data=JPEG, content_type="image/jpeg")
    response = client.get(f"/v1/plots/{NORTH_BLOCK}/photo")
    assert response.status_code == 200
    assert response.content == JPEG
    assert response.headers["content-type"] == "image/jpeg"
    assert response.headers["x-content-type-options"] == "nosniff"
    assert response.headers["cache-control"] == "no-store"


def test_get_reads_the_object_from_the_bucket(client, s3):
    # Proves GET reads S3, not something cached by the upload: change the object directly.
    upload(client)
    s3.inspect.put_object(Bucket=s3.bucket, Key=KEY, Body=b"changed in S3", ContentType="image/png")
    response = client.get(f"/v1/plots/{NORTH_BLOCK}/photo")
    assert response.content == b"changed in S3"
    assert response.headers["content-type"] == "image/png"


def test_get_after_reupload_returns_the_new_photo(client, s3):
    upload(client)
    upload(client, data=JPEG, content_type="image/jpeg")
    response = client.get(f"/v1/plots/{NORTH_BLOCK}/photo")
    assert response.content == JPEG
    assert response.headers["content-type"] == "image/jpeg"


@pytest.mark.parametrize("plot_id", [UNKNOWN_PLOT, "not-a-uuid"])
def test_get_of_unknown_plot_is_404(client, s3, plot_id):
    body = assert_problem(client.get(f"/v1/plots/{plot_id}/photo"), 404, "NOT_FOUND")
    assert body["detail"] == "Plot not found"
    assert s3.clients_created == 0


def test_get_of_plot_without_photo_is_404(client, s3):
    body = assert_problem(client.get(f"/v1/plots/{NORTH_BLOCK}/photo"), 404, "NOT_FOUND")
    assert body["detail"] == "Plot has no photo"
    assert s3.clients_created == 0


def test_missing_object_in_s3_is_503_and_logged(client, s3, caplog):
    upload(client)
    s3.delete(KEY)  # moto answers 404 NoSuchKey; real S3 without s3:ListBucket answers 403
    with caplog.at_level(logging.WARNING, logger="routers.plots"):
        response = client.get(f"/v1/plots/{NORTH_BLOCK}/photo")
    body = assert_problem(response, 503, "UNAVAILABLE")
    assert body["detail"] == "Photo storage unavailable"
    assert response.headers["retry-after"] == "5"
    assert "S3 download failed" in caplog.text
    assert "NoSuchKey" in caplog.text


def test_access_denied_on_get_is_503_and_logged(client, s3, caplog):
    upload(client)
    s3.fail("GetObject", access_denied("GetObject"))
    with caplog.at_level(logging.WARNING, logger="routers.plots"):
        response = client.get(f"/v1/plots/{NORTH_BLOCK}/photo")
    assert_problem(response, 503, "UNAVAILABLE")
    assert "AccessDenied" in caplog.text


@pytest.mark.parametrize("failure", ["no-credentials", "read-timeout", "s3-down"])
def test_s3_failure_on_get_is_503(client, s3, failure):
    upload(client)
    if failure == "no-credentials":
        with s3.without_credentials():
            response = client.get(f"/v1/plots/{NORTH_BLOCK}/photo")
    else:
        error = {
            "read-timeout": ReadTimeoutError(endpoint_url="https://s3"),
            "s3-down": EndpointConnectionError(endpoint_url="https://s3"),
        }[failure]
        s3.fail("GetObject", error)
        response = client.get(f"/v1/plots/{NORTH_BLOCK}/photo")
    assert_problem(response, 503, "UNAVAILABLE")
    assert response.headers["retry-after"] == "5"


# --- Plot deletion -------------------------------------------------------------------


def test_delete_plot_with_photo_is_204_and_removes_the_row(client, db_file, s3):
    upload(client)
    response = client.delete(f"/v1/plots/{NORTH_BLOCK}")
    assert response.status_code == 204
    assert stored(db_file) == []
    assert client.get(f"/v1/plots/{NORTH_BLOCK}").status_code == 404
    # The S3 object stays: the server's IAM policy has no s3:DeleteObject.
    assert s3.objects() == {KEY: (PNG, "image/png")}


# --- The S3 client -------------------------------------------------------------------


def test_s3_client_uses_region_and_timeouts_from_settings(monkeypatch, client):
    made = {}

    def fake_client(service, **kwargs):
        made.update(service=service, **kwargs)
        return "client"

    monkeypatch.setattr(boto3, "client", fake_client)
    assert plots._s3_client(client.app.state.settings) == "client"
    config = made["config"]
    assert made["service"] == "s3"
    assert made["region_name"] == "us-east-1"
    assert set(made) == {"service", "region_name", "config"}  # never credentials
    assert config.connect_timeout == 3
    assert config.read_timeout == 10
    assert config.retries == {"max_attempts": 3, "mode": "standard"}


def test_bucket_is_read_from_settings_at_startup(monkeypatch, db_file, s3):
    # Settings are read when the app starts: a bucket changed later is not used.
    with TestClient(app) as client:
        monkeypatch.setenv("AWS_S3_BUCKET", "another-bucket")
        assert upload(client).status_code == 201
    assert s3.objects() == {KEY: (PNG, "image/png")}


# --- plot_photos is created at startup -----------------------------------------------


def _tables(path: Path) -> set[str]:
    con = sqlite3.connect(path)
    try:
        return {row[0] for row in con.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    finally:
        con.close()


def test_startup_creates_plot_photos_and_keeps_existing_rows(db_file, s3):
    assert "plot_photos" not in _tables(db_file)  # seed_registry.sh does not create it
    with TestClient(app) as client:
        upload(client)
    assert "plot_photos" in _tables(db_file)
    with TestClient(app):  # a second start changes nothing
        pass
    assert stored(db_file) == [(NORTH_BLOCK, KEY, "image/png")]


def test_startup_with_unavailable_database_logs_and_starts(tmp_path, monkeypatch, caplog):
    monkeypatch.setenv("DATABASE_URL", sqlite_url(tmp_path / "missing.db"))
    with caplog.at_level(logging.WARNING, logger="db"):
        with TestClient(app) as client:
            assert client.get("/health").status_code == 200
    assert "Could not create plot_photos" in caplog.text
    assert "SQLITE_CANTOPEN" in caplog.text


def test_startup_fails_on_a_database_bug(db_file):
    con = sqlite3.connect(db_file)
    con.execute("CREATE INDEX plot_photos ON farms (name)")  # the name is taken
    con.commit()
    con.close()
    with pytest.raises(Exception, match="already an index named plot_photos"):
        with TestClient(app):
            pass
