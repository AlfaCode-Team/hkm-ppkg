<?php

declare(strict_types=1);

namespace Composer\Package\Version;

use Composer\Semver\VersionParser as SemverVersionParser;

/// composer's own subclass of the semver parser, kept under this name too so a
/// plugin type-hinting either one resolves.
class VersionParser extends SemverVersionParser
{
    public const DEFAULT_BRANCH_ALIAS = '9999999-dev';
}
