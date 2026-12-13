<?php

declare(strict_types=1);

namespace Composer\Package;

use Ppkg\Bridge;

/// The project's own package.
///
/// The setters are the interesting half: a plugin that calls `setExtra()` or
/// `setAutoload()` on the ROOT package is changing what the autoloader dump
/// will contain, and ppkg has not dumped it yet when plugins run. So those two
/// are forwarded to ppkg over the bridge rather than mutated locally — a local
/// mutation would be "parsed and not honoured", the worst state the project's
/// rules name.
class RootPackage extends CompletePackage implements RootPackageInterface
{
    public function getAliases(): array
    {
        $v = $this->data['aliases'] ?? [];
        return \is_array($v) ? $v : [];
    }

    public function getMinimumStability(): string
    {
        $v = $this->data['minimum-stability'] ?? 'stable';
        return \is_string($v) ? $v : 'stable';
    }

    public function getStabilityFlags(): array
    {
        $v = $this->data['stability-flags'] ?? [];
        return \is_array($v) ? $v : [];
    }

    public function getReferences(): array
    {
        $v = $this->data['references'] ?? [];
        return \is_array($v) ? $v : [];
    }

    public function getPreferStable(): bool
    {
        return (bool) ($this->data['prefer-stable'] ?? false);
    }

    public function getConfig(): array
    {
        $v = $this->data['config'] ?? [];
        return \is_array($v) ? $v : [];
    }

    public function setAutoload(array $autoload): void
    {
        $this->data['autoload'] = $autoload;
        Bridge::get()->call('root.setAutoload', ['autoload' => $autoload]);
    }

    public function setDevAutoload(array $devAutoload): void
    {
        $this->data['autoload-dev'] = $devAutoload;
        Bridge::get()->call('root.setDevAutoload', ['autoload' => $devAutoload]);
    }

    public function setExtra(array $extra): void
    {
        $this->data['extra'] = $extra;
        Bridge::get()->call('root.setExtra', ['extra' => $extra]);
    }

    // The rest change the RESOLVE, which has already happened by the time a
    // plugin runs. Each throws with its own name rather than pretending.

    public function setRequires(array $requires): void
    {
        $this->refuse('setRequires');
    }

    public function setDevRequires(array $devRequires): void
    {
        $this->refuse('setDevRequires');
    }

    public function setConflicts(array $conflicts): void
    {
        $this->refuse('setConflicts');
    }

    public function setProvides(array $provides): void
    {
        $this->refuse('setProvides');
    }

    public function setReplaces(array $replaces): void
    {
        $this->refuse('setReplaces');
    }

    public function setStabilityFlags(array $stabilityFlags): void
    {
        $this->refuse('setStabilityFlags');
    }

    public function setMinimumStability(string $minimumStability): void
    {
        $this->refuse('setMinimumStability');
    }

    public function setPreferStable(bool $preferStable): void
    {
        $this->refuse('setPreferStable');
    }

    public function setConfig(array $config): void
    {
        $this->refuse('setConfig');
    }

    public function setReferences(array $references): void
    {
        $this->refuse('setReferences');
    }

    public function setAliases(array $aliases): void
    {
        $this->refuse('setAliases');
    }

    public function setSuggests(array $suggests): void
    {
        $this->data['suggest'] = $suggests;
    }

    private function refuse(string $method): never
    {
        throw new \Ppkg\UnsupportedApi(
            static::class . '::' . $method . '()',
            'It changes the resolve, which ppkg has already completed before any plugin runs.'
        );
    }
}
