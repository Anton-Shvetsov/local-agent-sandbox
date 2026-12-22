from stats import mean, median


def test_mean():
    assert mean([1.0, 2.0, 3.0]) == 2.0


def test_median_odd():
    assert median([3.0, 1.0, 2.0]) == 2.0


def test_median_even():
    assert median([4.0, 1.0, 3.0, 2.0]) == 2.5
