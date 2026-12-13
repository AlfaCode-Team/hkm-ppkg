<?php

declare(strict_types=1);

namespace Composer\Repository;

use Composer\Installer\InstallationManager;
use Composer\Package\PackageInterface;

interface WritableRepositoryInterface extends RepositoryInterface
{
    public function write(bool $devMode, InstallationManager $installationManager): void;

    public function addPackage(PackageInterface $package): void;

    public function removePackage(PackageInterface $package): void;

    public function getCanonicalPackages(): array;

    public function reload(): void;
}
