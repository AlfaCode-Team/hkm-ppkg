<?php

declare(strict_types=1);

namespace Composer\Repository;

use Composer\Package\PackageInterface;

interface RepositoryInterface extends \Countable
{
    public const SEARCH_FULLTEXT = 0;
    public const SEARCH_NAME = 1;
    public const SEARCH_VENDOR = 2;

    public function hasPackage(PackageInterface $package): bool;

    public function findPackage(string $name, $constraint): ?PackageInterface;

    public function findPackages(string $name, $constraint = null): array;

    public function getPackages(): array;

    public function loadPackages(array $packageNameMap, array $acceptableStabilities, array $stabilityFlags, array $alreadyLoaded = []): array;

    public function search(string $query, int $mode = 0, ?string $type = null): array;

    public function getProviders(string $packageName): array;

    public function getRepoName(): string;
}
