<?php

declare(strict_types=1);

namespace Composer\Repository;

use Ppkg\UnsupportedApi;

class RepositoryManager
{
    public function __construct(private InstalledRepositoryInterface $localRepository)
    {
    }

    public function getLocalRepository(): InstalledRepositoryInterface
    {
        return $this->localRepository;
    }

    public function getRepositories(): array
    {
        // Composer returns the configured REMOTE repositories here. ppkg has
        // them, but handing back objects whose `findPackages` would hit the
        // network from inside a plugin is a capability nothing has measured,
        // so the list is refused rather than half-served.
        throw new UnsupportedApi(
            'Composer\\Repository\\RepositoryManager::getRepositories()',
            'ppkg does not let a plugin query remote repositories; the resolve is complete before plugins run.'
        );
    }

    public function findPackage(string $name, $constraint)
    {
        return $this->localRepository->findPackage($name, $constraint);
    }

    public function findPackages(string $name, $constraint)
    {
        return $this->localRepository->findPackages($name, $constraint);
    }

    public function addRepository(RepositoryInterface $repository): void
    {
        throw new UnsupportedApi(
            'Composer\\Repository\\RepositoryManager::addRepository()',
            'The resolve is complete before plugins run, so a repository added here could not contribute a package.'
        );
    }
}
