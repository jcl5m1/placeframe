"""LightGlue matching after CUDA out of memory (src/localize.py match_with_oom_retry, task #445)."""

import pytest
import torch
from src.localize import match_with_oom_retry


def fake_matcher(fails_above: int, calls: list):
    def match(pairs, keypoints, descriptors, sizes, batch_size):
        calls.append(batch_size)
        if batch_size > fails_above:
            raise torch.OutOfMemoryError("CUDA out of memory. Tried to allocate 2.24 GiB")
        return {p: ("matches", batch_size) for p in pairs}

    return match


def test_the_pairs_are_matched_again_in_smaller_batches() -> None:
    calls: list = []
    pairs = [(str(i), "query") for i in range(12)]
    out = match_with_oom_retry(pairs, {}, {}, {}, 12, matcher=fake_matcher(3, calls))
    assert calls == [12, 3] and set(out) == set(pairs)


def test_no_retry_without_out_of_memory() -> None:
    calls: list = []
    match_with_oom_retry([("1", "query")], {}, {}, {}, 8, matcher=fake_matcher(100, calls))
    assert calls == [8]


def test_out_of_memory_with_batches_of_one_is_raised() -> None:
    calls: list = []
    with pytest.raises(torch.OutOfMemoryError):
        match_with_oom_retry([("1", "query")] * 5, {}, {}, {}, 5, matcher=fake_matcher(0, calls))
    assert calls == [5, 1]
