<?php

declare(strict_types=1);

namespace Composer\Semver\Constraint;

use Ppkg\Bridge;
use Ppkg\UnsupportedApi;

/// A conjunction or disjunction of constraints.
///
/// ppkg's own constraint representation is already a disjunction of
/// conjunctions, so a nested MultiConstraint is handed over as the expression
/// text it renders to and parsed once on the Zig side. The handles of the
/// children are kept so `getConstraints()` can answer with the same objects a
/// plugin passed in, which matters: `composer/installers` compares identity.
class MultiConstraint extends PpkgConstraint
{
    /** @var ConstraintInterface[] */
    protected array $constraints;
    protected bool $conjunctive;

    public function __construct(array $constraints, $conjunctive = true)
    {
        if (\count($constraints) < 1) {
            throw new \InvalidArgumentException(
                'Must provide at least one constraint for a MultiConstraint.'
            );
        }
        $this->constraints = $constraints;
        $this->conjunctive = (bool) $conjunctive;

        $parts = [];
        $handles = [];
        foreach ($constraints as $c) {
            $parts[] = (string) $c;
            if (!$c instanceof PpkgConstraint) {
                throw new UnsupportedApi(
                    'Composer\\Semver\\Constraint\\MultiConstraint::__construct()',
                    'It was given a ' . \get_class($c) . ', which ppkg did not create and cannot interpret.'
                );
            }
            $handles[] = $c->ppkgHandle();
        }

        // composer's own `__toString`, brackets included. For DISPLAY only.
        $this->prettyString = '[' . implode($this->conjunctive ? ' ' : ' || ', $parts) . ']';

        // Combined by HANDLE, not by re-parsing the string above.
        //
        // Two bugs lived in the line this replaces. It read the handle as
        // `(int)` of the reply — and `semver.parse` answers with an OBJECT, so
        // the cast produced 1 for every MultiConstraint ever built, which is
        // whatever constraint the run happened to parse first. And it handed
        // the rendered text back to be parsed, which cannot work once a child
        // is itself a MultiConstraint: that child renders bracketed, and no
        // parser reads a bracketed expression.
        $r = Bridge::get()->call('semver.combine', [
            'handles' => $handles,
            'conjunctive' => $this->conjunctive,
        ]);
        if (!\is_array($r) || !isset($r['handle'])) {
            throw new \RuntimeException('ppkg bridge: semver.combine returned no handle.');
        }
        $this->handle = (int) $r['handle'];
    }

    /** @return ConstraintInterface[] */
    public function getConstraints(): array
    {
        return $this->constraints;
    }

    public function isConjunctive(): bool
    {
        return $this->conjunctive;
    }

    public function isDisjunctive(): bool
    {
        return !$this->conjunctive;
    }

    public static function create(array $constraints, $conjunctive = true)
    {
        if (\count($constraints) === 0) {
            return new MatchAllConstraint();
        }
        if (\count($constraints) === 1) {
            return $constraints[array_key_first($constraints)];
        }
        return new self($constraints, $conjunctive);
    }
}
