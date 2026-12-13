<?php

declare(strict_types=1);

namespace Composer\Semver\Constraint;

use Ppkg\Bridge;

/// `*` — accepts everything.
class MatchAllConstraint extends PpkgConstraint
{
    public function __construct()
    {
        $this->prettyString = '*';
        $this->handle = (int) Bridge::get()->call('semver.parse', ['text' => '*']);
    }
}
