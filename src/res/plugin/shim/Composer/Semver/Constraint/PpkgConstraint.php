<?php

declare(strict_types=1);

namespace Composer\Semver\Constraint;

use Ppkg\Bridge;
use Ppkg\UnsupportedApi;

/// The shared body of every constraint the shim hands a plugin.
///
/// Why this exists instead of a PHP reimplementation of composer/semver: ppkg
/// already has a semver engine in Zig with a recorded corpus behind it. A
/// second implementation here would be a second set of answers to the same
/// questions, and the first time the two disagreed the project would resolve
/// one way and report the other. So every semantic question — matching,
/// bounds, subset, intersection — is asked of ppkg over the bridge, and this
/// class holds only the HANDLE ppkg gave back plus the pretty string a plugin
/// may print.
abstract class PpkgConstraint implements ConstraintInterface
{
    /// ppkg's handle for the parsed constraint. Parsed once, asked many times.
    protected int $handle;

    protected string $prettyString;

    public function matches(ConstraintInterface $provider)
    {
        if (!$provider instanceof self) {
            // A plugin handed us a constraint object the shim did not make.
            // Answering would mean guessing at its semantics, which is the one
            // thing this design refuses to do.
            throw new UnsupportedApi(
                static::class . '::matches()',
                'The constraint passed in is a ' . \get_class($provider) . ', which ppkg did not create and cannot interpret.'
            );
        }
        return (bool) Bridge::get()->call('semver.matches', ['a' => $this->handle, 'b' => $provider->handle]);
    }

    public function compile($otherOperator)
    {
        // composer/semver's code-generation fast path: it returns PHP source
        // that `CompilingMatcher` eval()s. Emitting PHP from here would mean a
        // second semver implementation living inside a string, which is the
        // thing this class exists to avoid. Refused by name.
        throw new UnsupportedApi(
            static::class . '::compile()',
            'It is composer/semver\'s eval-based fast path; ppkg answers constraint questions over its bridge instead.'
        );
    }

    public function getLowerBound()
    {
        return $this->bound('lower');
    }

    public function getUpperBound()
    {
        return $this->bound('upper');
    }

    private function bound(string $which): Bound
    {
        $r = Bridge::get()->call('semver.bound', ['handle' => $this->handle, 'which' => $which]);
        if (!\is_array($r) || !isset($r['version'])) {
            throw new \RuntimeException('ppkg bridge: semver.bound returned no version for the ' . $which . ' bound.');
        }
        return new Bound((string) $r['version'], (bool) ($r['inclusive'] ?? false));
    }

    public function getPrettyString()
    {
        return $this->prettyString;
    }

    public function setPrettyString($prettyString)
    {
        $this->prettyString = (string) $prettyString;
    }

    public function __toString()
    {
        return $this->prettyString;
    }

    /// The handle, for the bridge-backed helpers in `Intervals`.
    public function ppkgHandle(): int
    {
        return $this->handle;
    }
}
