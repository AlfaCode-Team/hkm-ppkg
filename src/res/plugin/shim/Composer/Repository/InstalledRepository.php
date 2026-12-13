<?php

declare(strict_types=1);

namespace Composer\Repository;

use Composer\Installer\InstallationManager;
use Composer\Package\PackageInterface;
use Ppkg\UnsupportedApi;

/// The installed set, as ppkg recorded it.
///
/// Read-only: ppkg has already written `installed.json` when plugins run, so
/// `addPackage`/`removePackage`/`write` would change nothing that is still
/// about to be written. Each refuses by name rather than succeeding silently.
class InstalledRepository implements InstalledRepositoryInterface
{
    /** @param PackageInterface[] $packages */
    public function __construct(private array $packages, private string $name = 'installed')
    {
    }

    public function getPackages(): array
    {
        return $this->packages;
    }

    public function getCanonicalPackages(): array
    {
        return $this->packages;
    }

    public function count(): int
    {
        return \count($this->packages);
    }

    public function getRepoName(): string
    {
        return $this->name;
    }

    public function hasPackage(PackageInterface $package): bool
    {
        foreach ($this->packages as $p) {
            if ($p->getName() === $package->getName() && $p->getVersion() === $package->getVersion()) {
                return true;
            }
        }
        return false;
    }

    public function findPackage(string $name, $constraint): ?PackageInterface
    {
        $found = $this->findPackages($name, $constraint);
        return $found[0] ?? null;
    }

    public function findPackages(string $name, $constraint = null): array
    {
        $name = strtolower($name);
        $out = [];
        foreach ($this->packages as $p) {
            if ($p->getName() !== $name) {
                continue;
            }
            if ($constraint === null) {
                $out[] = $p;
                continue;
            }
            // A constraint narrows the match. Asking ppkg keeps the one
            // semver implementation; building a second comparison here is
            // exactly what the shim exists to avoid.
            if (\is_string($constraint)) {
                $constraint = \Composer\Semver\VersionParser::shared()->parseConstraints($constraint);
            }
            $version = \Composer\Semver\VersionParser::shared()->parseConstraints('==' . $p->getVersion());
            if ($constraint->matches($version)) {
                $out[] = $p;
            }
        }
        return $out;
    }

    public function getProviders(string $packageName): array
    {
        $out = [];
        foreach ($this->packages as $p) {
            foreach ($p->getProvides() as $link) {
                if ($link->getTarget() === strtolower($packageName)) {
                    $out[$p->getName()] = [
                        'name' => $p->getName(),
                        'description' => $p instanceof \Composer\Package\CompletePackageInterface ? $p->getDescription() : '',
                        'type' => $p->getType(),
                    ];
                }
            }
        }
        return $out;
    }

    public function search(string $query, int $mode = 0, ?string $type = null): array
    {
        $out = [];
        foreach ($this->packages as $p) {
            if ($type !== null && $p->getType() !== $type) {
                continue;
            }
            if (str_contains($p->getName(), strtolower($query))) {
                $out[] = ['name' => $p->getPrettyName(), 'description' => null];
            }
        }
        return $out;
    }

    public function loadPackages(array $packageNameMap, array $acceptableStabilities, array $stabilityFlags, array $alreadyLoaded = []): array
    {
        throw new UnsupportedApi(
            'Composer\\Repository\\InstalledRepository::loadPackages()',
            'It is the resolver\'s bulk loader; ppkg resolves in Zig and hands plugins the finished set.'
        );
    }

    public function write(bool $devMode, InstallationManager $installationManager): void
    {
        throw new UnsupportedApi(
            'Composer\\Repository\\InstalledRepository::write()',
            'ppkg has already written installed.json when plugins run.'
        );
    }

    public function addPackage(PackageInterface $package): void
    {
        throw new UnsupportedApi(
            'Composer\\Repository\\InstalledRepository::addPackage()',
            'The installed set is final when plugins run; adding to it here would change nothing on disk.'
        );
    }

    public function removePackage(PackageInterface $package): void
    {
        throw new UnsupportedApi(
            'Composer\\Repository\\InstalledRepository::removePackage()',
            'The installed set is final when plugins run; removing from it here would change nothing on disk.'
        );
    }

    public function reload(): void
    {
    }
}
