<?php

declare(strict_types=1);

namespace Composer\Semver;

use Composer\Semver\Constraint\ConstraintInterface;
use Composer\Semver\Constraint\MatchAllConstraint;
use Composer\Semver\Constraint\MatchNoneConstraint;
use Composer\Semver\Constraint\PpkgConstraint;
use Composer\Semver\Constraint\PpkgParsedConstraint;
use Ppkg\Bridge;
use Ppkg\UnsupportedApi;

/// Interval algebra over constraints, answered by ppkg.
///
/// `phpstan/extension-installer` calls `isSubsetOf` to decide whether an
/// extension's declared phpstan requirement covers the installed phpstan, so a
/// wrong answer here silently drops an extension from the generated config.
/// That is why it is not reimplemented in PHP: ppkg's engine has a recorded
/// corpus behind it and this file has none.
class Intervals
{
    public static function clear(): void
    {
        // composer/semver memoises interval decompositions per constraint
        // object; ppkg caches per handle on its own side and drops the table
        // when the plugin run ends. Nothing to clear here, and saying "nothing"
        // is correct rather than merely convenient.
    }

    public static function isSubsetOf(ConstraintInterface $candidate, ConstraintInterface $constraint)
    {
        return (bool) Bridge::get()->call('semver.isSubsetOf', [
            'candidate' => self::handleOf($candidate, __FUNCTION__),
            'constraint' => self::handleOf($constraint, __FUNCTION__),
        ]);
    }

    public static function haveIntersections(ConstraintInterface $a, ConstraintInterface $b)
    {
        return (bool) Bridge::get()->call('semver.haveIntersections', [
            'a' => self::handleOf($a, __FUNCTION__),
            'b' => self::handleOf($b, __FUNCTION__),
        ]);
    }

    public static function compactConstraint(ConstraintInterface $constraint)
    {
        $r = Bridge::get()->call('semver.compact', [
            'handle' => self::handleOf($constraint, __FUNCTION__),
        ]);
        if (!\is_array($r)) {
            throw new \RuntimeException('ppkg bridge: semver.compact returned no constraint.');
        }
        if (($r['kind'] ?? null) === 'all') {
            return new MatchAllConstraint();
        }
        if (($r['kind'] ?? null) === 'none') {
            return new MatchNoneConstraint();
        }
        // Built from the HANDLE ppkg registered for the compacted constraint.
        //
        // This used to re-parse `$r['text']`, and `text` is composer's
        // `MultiConstraint::__toString` spelling — `[>=1.0.0.0-dev <2.0.0.0-dev]`
        // — which neither parser accepts. Every compaction of a bounded
        // constraint threw `Could not parse version constraint [...]`, which is
        // how `phpstan/extension-installer` failed the first time it ran here.
        if (!isset($r['handle'])) {
            throw new \RuntimeException('ppkg bridge: semver.compact returned no handle.');
        }
        return new PpkgParsedConstraint((int) $r['handle'], (string) ($r['text'] ?? '*'));
    }

    public static function get(ConstraintInterface $constraint)
    {
        // composer returns its internal `Interval[]` plus a branch list here.
        // Handing a plugin ppkg's decomposition dressed as composer's objects
        // would be a claim about an internal representation that has no
        // recorded parity behind it, so it is refused by name instead.
        throw new UnsupportedApi(
            'Composer\\Semver\\Intervals::get()',
            'It exposes composer/semver\'s internal interval objects; ppkg answers isSubsetOf, haveIntersections and compactConstraint instead.'
        );
    }

    private static function handleOf(ConstraintInterface $c, string $fn): int
    {
        if (!$c instanceof PpkgConstraint) {
            throw new UnsupportedApi(
                'Composer\\Semver\\Intervals::' . $fn . '()',
                'It was passed a ' . \get_class($c) . ', which ppkg did not create and cannot interpret.'
            );
        }
        return $c->ppkgHandle();
    }
}
