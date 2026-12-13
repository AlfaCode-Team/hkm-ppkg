<?php

declare(strict_types=1);

namespace Composer\Package;

/// composer's abstract base. ppkg's `Package` does not extend it — the state
/// document already carries everything the base computed — but plugins
/// reference its STABILITIES table and its name-to-regexp helper, so both are
/// here with composer's own values.
abstract class BasePackage implements CompletePackageInterface
{
    public const STABILITY_STABLE = 0;
    public const STABILITY_RC = 5;
    public const STABILITY_BETA = 10;
    public const STABILITY_ALPHA = 15;
    public const STABILITY_DEV = 20;

    /** @var array<string, int> */
    public static array $stabilities = [
        'stable' => self::STABILITY_STABLE,
        'RC' => self::STABILITY_RC,
        'beta' => self::STABILITY_BETA,
        'alpha' => self::STABILITY_ALPHA,
        'dev' => self::STABILITY_DEV,
    ];

    /// `allow-plugins` and `--with` patterns: every `*` becomes `.*`, every
    /// other character is literal, and the match is CASE-INSENSITIVE. Taken
    /// from composer's own implementation, which `preg_quote`s first and then
    /// replaces the escaped stars.
    public static function packageNameToRegexp(string $allowPattern, string $wrap = '{^%s$}i'): string
    {
        $cleaned = str_replace('\\*', '.*', preg_quote($allowPattern));
        return $wrap === '%s' ? $cleaned : sprintf($wrap, $cleaned);
    }

    public static function packageNamesToRegexp(array $packageNames, string $wrap = '{^(?:%s)$}iD'): string
    {
        $patterns = [];
        foreach ($packageNames as $packageName) {
            $patterns[] = self::packageNameToRegexp($packageName, '%s');
        }
        return sprintf($wrap, implode('|', $patterns));
    }
}
