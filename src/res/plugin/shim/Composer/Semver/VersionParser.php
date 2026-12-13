<?php

declare(strict_types=1);

namespace Composer\Semver;

use Composer\Semver\Constraint\ConstraintInterface;
use Composer\Semver\Constraint\MatchAllConstraint;
use Composer\Semver\Constraint\MatchNoneConstraint;
use Composer\Semver\Constraint\PpkgParsedConstraint;
use Ppkg\Bridge;
use Ppkg\UnsupportedApi;

/// Version and constraint parsing, answered by ppkg.
///
/// Normalisation is NOT reimplemented here. ppkg's version parser is the one
/// with a recorded corpus behind it (several thousand rows diffed against
/// composer), and a second normaliser in PHP would be a second set of answers.
class VersionParser
{
    private static ?self $shared = null;

    public static function shared(): self
    {
        return self::$shared ??= new self();
    }

    /// `VersionParser::parseConstraints` — the whole expression grammar.
    public function parseConstraints($constraints): ConstraintInterface
    {
        $text = (string) $constraints;
        $r = Bridge::get()->call('semver.parseExpression', ['text' => $text]);
        if (!\is_array($r) || !isset($r['handle'])) {
            // ppkg refuses an unparseable constraint rather than accepting
            // nothing silently. composer throws `UnexpectedValueException`
            // here, and a plugin may well be catching that, so the shim throws
            // the same type with the same shape of message.
            throw new \UnexpectedValueException(
                'Could not parse version constraint ' . $text
            );
        }
        if (($r['kind'] ?? null) === 'all') {
            return new MatchAllConstraint();
        }
        if (($r['kind'] ?? null) === 'none') {
            return new MatchNoneConstraint();
        }
        return new PpkgParsedConstraint((int) $r['handle'], (string) ($r['pretty'] ?? $text));
    }

    /// `VersionParser::normalize`.
    public function normalize($version, $fullVersion = null): string
    {
        $r = Bridge::get()->call('semver.normalize', [
            'version' => (string) $version,
            'full' => $fullVersion === null ? null : (string) $fullVersion,
        ]);
        if (!\is_string($r)) {
            throw new \UnexpectedValueException(
                'Invalid version string "' . $version . '"'
            );
        }
        return $r;
    }

    /// `VersionParser::normalizeBranch`.
    public function normalizeBranch($name): string
    {
        $r = Bridge::get()->call('semver.normalizeBranch', ['name' => (string) $name]);
        if (!\is_string($r)) {
            throw new \UnexpectedValueException('Invalid branch name "' . $name . '"');
        }
        return $r;
    }

    public function parseNameVersionPairs(array $pairs): array
    {
        throw new UnsupportedApi(
            'Composer\\Semver\\VersionParser::parseNameVersionPairs()',
            'It is composer\'s CLI argument parser; ppkg parses its own arguments.'
        );
    }

    public static function parseStability($version)
    {
        $r = Bridge::get()->call('semver.stability', ['version' => (string) $version]);
        return \is_string($r) ? $r : 'stable';
    }

    public static function normalizeStability($stability)
    {
        $stability = strtolower((string) $stability);
        return $stability === 'rc' ? 'RC' : $stability;
    }
}
