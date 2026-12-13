<?php

declare(strict_types=1);

namespace Composer\Semver\Constraint;

use Ppkg\Bridge;

/// Accepts nothing. composer renders it as the empty string.
class MatchNoneConstraint extends PpkgConstraint
{
    public function __construct()
    {
        $this->prettyString = '';
        $this->handle = (int) Bridge::get()->call('semver.parseNone', []);
    }
}
