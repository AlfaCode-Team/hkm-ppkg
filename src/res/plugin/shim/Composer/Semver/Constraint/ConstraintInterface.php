<?php

declare(strict_types=1);

namespace Composer\Semver\Constraint;

/// Reproduced from composer/semver's declaration.
interface ConstraintInterface
{
    public function matches(ConstraintInterface $provider);

    public function compile($otherOperator);

    public function getUpperBound();

    public function getLowerBound();

    public function getPrettyString();

    public function setPrettyString($prettyString);

    public function __toString();
}
