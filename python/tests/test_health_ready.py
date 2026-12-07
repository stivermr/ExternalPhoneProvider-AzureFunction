import base64
import json
from unittest.mock import Mock

import azure.functions as func
import pytest
from jwcrypto import jwk

import function_app
import src.provider as provider_module
from src.jwe import JweDecryptor

_KEY = jwk.JWK.generate(kty="RSA", size=2048)
_PRIVATE_PEM = _KEY.export_to_pem(True, None).decode()
_PUBLIC_PEM = _KEY.export_to_pem(False, None).decode()
_EC_PRIVATE_PEM = jwk.JWK.generate(kty="EC", curve="P-256").export_to_pem(True, None).decode()

_HEALTH_FUNCTION = next(
    fn for fn in function_app.app.get_functions()
    if fn.get_function_name() == "health_ready"
)
_HEALTH_HANDLER = _HEALTH_FUNCTION.get_user_function()


@pytest.fixture(autouse=True)
def _isolate(monkeypatch):
    monkeypatch.delenv("EPP_DECRYPTION_KEY_PEM", raising=False)
    monkeypatch.setattr(function_app, "_decryptor", JweDecryptor(function_app.os.environ))
    monkeypatch.setattr(
        function_app,
        "_credentials",
        Mock(get_credentials=Mock(side_effect=AssertionError("unexpected credential call"))),
    )
    monkeypatch.setattr(
        provider_module.requests,
        "request",
        Mock(side_effect=AssertionError("unexpected provider HTTP call")),
    )


def _request(method="GET"):
    return func.HttpRequest(method=method, url="/api/health/ready", headers={}, params={}, body=b"")


def test_health_ready_registers_anonymous_get_and_head():
    bindings = [json.loads(item) for item in _HEALTH_FUNCTION.get_raw_bindings()]
    trigger = next(item for item in bindings if item.get("type") == "httpTrigger")
    assert trigger["route"] == "health/ready"
    assert {method.upper() for method in trigger["methods"]} == {"GET", "HEAD"}
    assert str(trigger["authLevel"]).lower() == "anonymous"


@pytest.mark.parametrize(
    "pem_value",
    [
        _PRIVATE_PEM,
        base64.b64encode(_PRIVATE_PEM.encode()).decode(),
    ],
)
def test_health_ready_returns_200_with_no_store_when_rsa_key_is_usable(monkeypatch, pem_value):
    monkeypatch.setenv("EPP_DECRYPTION_KEY_PEM", pem_value)

    get_response = _HEALTH_HANDLER(_request("GET"))
    assert get_response.status_code == 200
    assert get_response.headers["Cache-Control"] == "no-store"
    assert json.loads(get_response.get_body()) == {"status": "ready"}
    assert "BEGIN" not in get_response.get_body().decode()
    assert "PRIVATE" not in get_response.get_body().decode()

    head_response = _HEALTH_HANDLER(_request("HEAD"))
    assert head_response.status_code == 200
    assert head_response.headers["Cache-Control"] == "no-store"
    assert head_response.get_body() == b""


@pytest.mark.parametrize(
    "pem_value",
    [
        None,
        "",
        "   ",
        "not-a-pem-or-valid-key",
        _PUBLIC_PEM,
        _EC_PRIVATE_PEM,
    ],
)
def test_health_ready_returns_generic_503_when_decryption_key_unusable(monkeypatch, pem_value):
    if pem_value is None:
        monkeypatch.delenv("EPP_DECRYPTION_KEY_PEM", raising=False)
    else:
        monkeypatch.setenv("EPP_DECRYPTION_KEY_PEM", pem_value)

    get_response = _HEALTH_HANDLER(_request("GET"))
    assert get_response.status_code == 503
    assert get_response.headers["Cache-Control"] == "no-store"
    assert json.loads(get_response.get_body()) == {"status": "unavailable"}

    head_response = _HEALTH_HANDLER(_request("HEAD"))
    assert head_response.status_code == 503
    assert head_response.headers["Cache-Control"] == "no-store"
    assert head_response.get_body() == b""
