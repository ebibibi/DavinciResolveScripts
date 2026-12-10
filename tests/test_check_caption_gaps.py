import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "opus_free_edit"))
import check_caption_gaps as cg  # noqa: E402

SRT = """1
00:23:04,567 --> 00:23:09,357
誰ですよっていうね

2
00:23:09,533 --> 00:23:13,583
OpenID Connectの、IDトークン構

3
00:23:18,387 --> 00:23:21,857
ねOpenID Connectと

4
00:23:22,100 --> 00:23:25,000
えびフライ：ほんとに？

5
00:23:25,300 --> 00:23:27,000
続き
"""


def test_parse_srt_reads_times_and_text():
    cues = cg.parse_srt(SRT)
    assert len(cues) == 5
    assert cues[1][0] == 23 * 60 + 9.533
    assert cues[3][2] == "えびフライ：ほんとに？"


def test_flags_gap_where_a_pause_was_kept():
    found = cg.gaps(cg.parse_srt(SRT), 2.5, [])
    assert len(found) == 1
    e0, s1, before, after = found[0]
    assert round(s1 - e0, 2) == 4.8
    assert before == "OpenID Connectの、IDトークン構"


def test_ignored_range_suppresses_gap():
    assert cg.gaps(cg.parse_srt(SRT), 2.5, [(1394.0, 1397.0)]) == []


def test_short_gaps_pass():
    assert cg.gaps(cg.parse_srt(SRT), 5.0, []) == []


def test_main_exit_codes(tmp_path, capsys):
    p = tmp_path / "c.srt"
    p.write_text(SRT, encoding="utf-8")
    assert cg.main([str(p)]) == 1
    assert cg.main([str(p), "--max", "5"]) == 0
    assert cg.main([str(tmp_path / "missing.srt")]) == 2
    empty = tmp_path / "e.srt"
    empty.write_text("", encoding="utf-8")
    assert cg.main([str(empty)]) == 2
