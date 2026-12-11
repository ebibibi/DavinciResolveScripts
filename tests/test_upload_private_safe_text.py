import importlib.util
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "upload_private", Path(__file__).resolve().parents[1] / "opus_free_edit" / "upload_private.py")
upload_private = importlib.util.module_from_spec(spec)
spec.loader.exec_module(upload_private)


def test_angle_brackets_become_full_width(capsys):
    text = '"" | openssl s_client -connect www.google.com:443 2>&1 | Select-String "<group>"'
    safe = upload_private.youtube_safe("description", text)
    assert "<" not in safe and ">" not in safe
    assert "2＞&1" in safe and "＜group＞" in safe
    assert "replaced" in capsys.readouterr().out


def test_text_without_brackets_is_unchanged(capsys):
    text = "RSA → ECDHE → X25519MLKEM768"
    assert upload_private.youtube_safe("title", text) == text
    assert capsys.readouterr().out == ""
