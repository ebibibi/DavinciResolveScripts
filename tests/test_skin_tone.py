"""The yellow cast is found and removed on skin only."""
import subprocess
import sys
from pathlib import Path

import numpy as np
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "opus_free_edit"))
import skin_tone as st  # noqa: E402

FACE = (0, 0, 100, 100)
YELLOW_SKIN = (223, 172, 127)  # forehead of the 2026-12-15 recording
NATURAL_SKIN = (215, 165, 145)


def flat(rgb):
    return np.full((100, 100, 3), rgb, np.uint8)


def test_yellow_skin_is_over_the_limit_and_graded_skin_is_not():
    assert st.skin_tone(flat(YELLOW_SKIN), FACE)[0] > st.MAX_HUE
    assert st.skin_tone(st.grade(flat(YELLOW_SKIN)), FACE)[0] < st.MAX_HUE


def test_natural_skin_passes():
    assert st.skin_tone(flat(NATURAL_SKIN), FACE)[0] < st.MAX_HUE


@pytest.mark.parametrize("rgb", [(240, 238, 237), (24, 30, 72), (23, 20, 18), (128, 128, 128)])
def test_cords_logo_and_navy_hoodie_keep_their_colour(rgb):
    assert np.abs(st.grade(flat(rgb)).astype(int) - rgb).max() <= 1


def test_lut_equals_grade():
    picture = np.random.default_rng(1).integers(0, 256, (40, 50, 3), dtype=np.uint8)
    assert np.array_equal(st.apply_lut(st.build_lut(), picture), st.grade(picture))


def test_limit_green_caps_spill_without_touching_the_input():
    picture = flat((100, 180, 60))
    assert tuple(st.limit_green(picture)[0, 0]) == (100, 100, 60)
    assert tuple(picture[0, 0]) == (100, 180, 60)


def test_face_outside_the_picture_is_an_error():
    with pytest.raises(ValueError):
        st.skin_tone(flat(NATURAL_SKIN), (500, 500, 50, 50))


def test_unreadable_video_exits_2(tmp_path):
    run = subprocess.run([sys.executable, st.__file__, str(tmp_path / "missing.mp4")], capture_output=True, text=True)
    assert run.returncode == 2
    assert "ERROR" in run.stdout
