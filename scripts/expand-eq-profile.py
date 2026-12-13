#!/usr/bin/env python3
"""Fit 50 distinct peaking filters to an Equalizer APO-style EQ profile."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import math
from pathlib import Path
import re

import numpy as np
from scipy.optimize import least_squares


RATES = (44100, 48000)
FREQUENCIES = np.geomspace(20, 20000, 500)
CENTERS = np.rint(np.geomspace(20, 20000, 50)).astype(int)
Q = 1.15
NUMBER = r"[-+]?(?:\d+(?:\.\d*)?|\.\d+)"
PREAMP = re.compile(rf"Preamp:\s*({NUMBER})\s*dB", re.IGNORECASE)
FILTER = re.compile(
    rf"Filter\s+\d+:\s*(ON|OFF)\s+PK\s+Fc\s+({NUMBER})\s*Hz"
    rf"\s+Gain\s+({NUMBER})\s*dB\s+Q\s+({NUMBER})",
    re.IGNORECASE,
)


@dataclass
class Profile:
    name: str
    preamp: float
    filters: list[tuple[float, float, float]]  # center, gain, Q


def read_profiles(path: Path) -> list[Profile]:
    profiles = [Profile(path.stem, 0.0, [])]
    for line_number, line in enumerate(path.read_text().splitlines(), 1):
        line = line.rstrip("\\").strip()
        profile = profiles[-1]
        if not line or line.startswith("#"):
            continue
        if line.startswith("Name:"):
            name = line.partition(":")[2].strip()
            if profile.filters:
                profiles.append(Profile(name, 0.0, []))
            else:
                profile.name = name
            continue
        if match := PREAMP.fullmatch(line):
            profile.preamp = float(match[1])
            continue
        if match := FILTER.fullmatch(line):
            hz, gain, q = map(float, match.groups()[1:])
            if match[1].upper() == "ON":
                if not 0 < hz < max(RATES) / 2 or not q > 0:
                    raise ValueError(f"{path}:{line_number}: filter center or Q is out of range")
                profile.filters.append((hz, gain, q))
            continue
        raise ValueError(f"{path}:{line_number}: expected Name, Preamp or a PK filter")
    if any(not p.filters or not p.name for p in profiles):
        raise ValueError(f"{path}: each profile needs a name and at least one enabled filter")
    return profiles


def bell_terms(hz: np.ndarray, centers: np.ndarray, qs: np.ndarray, rate: int):
    w = 2 * np.pi * hz[:, None] / rate
    fc = 2 * np.pi * centers / rate
    real = (np.cos(w) - np.cos(fc)) ** 2
    imaginary = (np.sin(w) * np.sin(fc) / (2 * qs)) ** 2
    return real, imaginary


def bell_response(terms, gains: np.ndarray):
    real, imaginary = terms
    a = 10 ** (gains / 20)  # squared amplitude term in the RBJ peak formula
    up, down = imaginary * a, imaginary / a
    numerator, denominator = real + up, real + down
    response = 10 * np.log10(numerator / denominator)
    derivative = 0.5 * (up / numerator + down / denominator)
    return response, derivative


def fit(profile: Profile, strength: float):
    centers, gains, qs = np.asarray(profile.filters).T
    target_parts = []
    for rate in RATES:
        # A filter above this sample rate's Nyquist has no valid response at that rate.
        use = centers < rate / 2
        terms = bell_terms(FREQUENCIES, centers[use], qs[use], rate)
        target_parts.append(strength * bell_response(terms, gains[use])[0].sum(axis=1))
    target = np.concatenate(target_parts)
    rate_terms = [bell_terms(FREQUENCIES, CENTERS, np.full(len(CENTERS), Q), rate) for rate in RATES]
    terms = tuple(np.concatenate(pair) for pair in zip(*rate_terms))
    # Penalize abrupt changes between adjacent filter gains to avoid cancelling fit coefficients.
    curvature = 0.06 * np.diff(np.eye(len(CENTERS)), n=2, axis=0)

    def residual(gains):
        response, _ = bell_response(terms, gains)
        return np.concatenate([response.sum(axis=1) - target, curvature @ gains])

    def jacobian(gains):
        _, derivative = bell_response(terms, gains)
        return np.vstack([derivative, curvature])

    solution = least_squares(residual, np.zeros(len(CENTERS)), jac=jacobian, bounds=(-24, 24))
    if not solution.success:
        raise ValueError(f"{profile.name}: {solution.message}")
    fitted = np.round(solution.x, 3)
    error = residual(fitted)[:len(target)]
    return fitted, float(np.max(np.abs(error))), float(np.sqrt(np.mean(error**2)))


def formatted(profile: Profile, gains: np.ndarray, strength: float) -> str:
    name = f"{profile.name} 50-band" + (f" ({strength:g}x)" if strength != 1 else "")
    lines = [f"Name: {name}", f"Preamp: {profile.preamp:g} dB"]
    for i, (hz, gain) in enumerate(zip(CENTERS, gains), 1):
        lines.append(f"Filter {i}: ON PK Fc {hz} Hz Gain {gain:g} dB Q {Q:g}")
    return "\n".join(lines) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", type=Path, help="a filter text file with one or more named profiles")
    parser.add_argument("--out", type=Path, required=True, help="new directory for the fitted profiles")
    parser.add_argument("--strength", type=float, default=1.0, help="scale the target EQ response in dB, from 0 to 2")
    args = parser.parse_args()
    if not math.isfinite(args.strength) or not 0 <= args.strength <= 2:
        parser.error("--strength must be between 0 and 2")
    if args.out.exists():
        parser.error("--out must be a new directory")

    try:
        results = {}
        for profile in read_profiles(args.profile):
            stem = re.sub(r"[^\w-]+", "-", profile.name).strip("-")
            if not stem or stem in results:
                raise ValueError(f"duplicate or invalid file name for {profile.name}")
            gains, peak, rms = fit(profile, args.strength)
            results[stem] = (formatted(profile, gains, args.strength), peak, rms)
    except (OSError, ValueError) as error:
        parser.error(str(error))

    args.out.mkdir(parents=True)
    for name, (payload, peak, rms) in results.items():
        (args.out / f"{name}.txt").write_text(payload)
        print(f"{name}: max {peak:.3f} dB, RMS {rms:.3f} dB response error at 44.1/48 kHz")


if __name__ == "__main__":
    main()
