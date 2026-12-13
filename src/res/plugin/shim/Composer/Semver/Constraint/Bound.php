<?php

declare(strict_types=1);

namespace Composer\Semver\Constraint;

/// One end of a version interval. Values follow composer/semver's `Bound`.
class Bound
{
    public function __construct(private string $version, private bool $isInclusive)
    {
    }

    public function getVersion(): string
    {
        return $this->version;
    }

    public function isInclusive(): bool
    {
        return $this->isInclusive;
    }

    public function isZero(): bool
    {
        return $this->getVersion() === '0.0.0.0-dev' && $this->isInclusive();
    }

    public function isPositiveInfinity(): bool
    {
        return $this->getVersion() === PHP_INT_MAX . '.0.0.0' && !$this->isInclusive();
    }

    public function compareTo(Bound $other, string $operator): bool
    {
        if (!\in_array($operator, ['<', '>'], true)) {
            throw new \InvalidArgumentException('Does not support any other operator other than > or <.');
        }
        return (bool) version_compare($this->getVersion(), $other->getVersion(), $operator);
    }

    public function __toString(): string
    {
        return $this->getVersion();
    }

    /// composer/semver's own sentinels, read from `Bound.php`.
    ///
    /// The exact strings matter: `isZero()` and `isPositiveInfinity()` compare
    /// against them literally, so `'0.0.0.0'` instead of `'0.0.0.0-dev'` would
    /// make a lower bound that IS zero report that it is not.
    public static function zero(): Bound
    {
        return new Bound('0.0.0.0-dev', true);
    }

    public static function positiveInfinity(): Bound
    {
        return new Bound(PHP_INT_MAX . '.0.0.0', false);
    }
}
