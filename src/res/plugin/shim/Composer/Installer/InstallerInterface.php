<?php

declare(strict_types=1);

namespace Composer\Installer;

use Composer\Package\PackageInterface;
use Composer\Repository\InstalledRepositoryInterface;

interface InstallerInterface
{
    public function supports(string $packageType);

    public function isInstalled(InstalledRepositoryInterface $repo, PackageInterface $package);

    public function download(PackageInterface $package, ?PackageInterface $prevPackage = null);

    public function prepare($type, PackageInterface $package, ?PackageInterface $prevPackage = null);

    public function cleanup($type, PackageInterface $package, ?PackageInterface $prevPackage = null);

    public function install(InstalledRepositoryInterface $repo, PackageInterface $package);

    public function update(InstalledRepositoryInterface $repo, PackageInterface $initial, PackageInterface $target);

    public function uninstall(InstalledRepositoryInterface $repo, PackageInterface $package);

    public function getInstallPath(PackageInterface $package);
}
