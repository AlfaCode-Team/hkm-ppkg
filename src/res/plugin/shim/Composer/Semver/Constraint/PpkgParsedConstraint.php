<?php

declare(strict_types=1);

namespace Composer\Semver\Constraint;

/// A constraint ppkg parsed from an expression.
///
/// composer/semver has no public class for "whatever `parseConstraints`
/// returned" — it hands back a `Constraint`, a `MultiConstraint` or one of the
/// match-all/none singletons depending on the text. The shim cannot do that
/// without reimplementing the grammar in PHP to decide which, so it returns
/// this instead, and a plugin that type-checks for a specific class is caught
/// by `preflight.php` before it runs rather than mis-answered here.
///
/// DECLARED DIVERGENCE: `parseConstraints('^1.0')` returns a `MultiConstraint`
/// under composer and a `PpkgParsedConstraint` here. Every method of
/// `ConstraintInterface` behaves the same; `instanceof MultiConstraint` and
/// `getConstraints()` do not.
final class PpkgParsedConstraint extends PpkgConstraint
{
    public function __construct(int $handle, string $prettyString)
    {
        $this->handle = $handle;
        $this->prettyString = $prettyString;
    }
}
