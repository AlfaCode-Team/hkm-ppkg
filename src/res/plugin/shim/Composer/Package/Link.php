<?php

declare(strict_types=1);

namespace Composer\Package;

use Composer\Semver\Constraint\ConstraintInterface;

/// One `require` / `conflict` / `provide` / `replace` entry.
class Link
{
    public const TYPE_REQUIRE = 'requires';
    public const TYPE_DEV_REQUIRE = 'devRequires';
    public const TYPE_PROVIDE = 'provides';
    public const TYPE_CONFLICT = 'conflicts';
    public const TYPE_REPLACE = 'replaces';
    public const TYPE_DOES_NOT_REQUIRE = 'does not require';

    public function __construct(
        private string $source,
        private string $target,
        private ConstraintInterface $constraint,
        private string $description = 'relates to',
        private ?string $prettyConstraint = null
    ) {
    }

    public function getDescription(): string
    {
        return $this->description;
    }

    public function getSource(): string
    {
        return $this->source;
    }

    public function getTarget(): string
    {
        return $this->target;
    }

    public function getConstraint(): ConstraintInterface
    {
        return $this->constraint;
    }

    public function getPrettyConstraint(): string
    {
        if ($this->prettyConstraint === null) {
            throw new \UnexpectedValueException(sprintf(
                'Link %s has been misconfigured and had no prettyConstraint given.',
                $this
            ));
        }
        return $this->prettyConstraint;
    }

    public function __toString(): string
    {
        return $this->source . ' ' . $this->description . ' ' . $this->target . ' (' . $this->constraint . ')';
    }

    public function getPrettyString(PackageInterface $sourcePackage): string
    {
        return $sourcePackage->getPrettyString() . ' ' . $this->description . ' ' . $this->target . ' (' . $this->constraint . ')';
    }
}
