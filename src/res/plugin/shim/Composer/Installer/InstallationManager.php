<?php

declare(strict_types=1);

namespace Composer\Installer;

use Composer\Package\PackageInterface;
use Ppkg\Bridge;
use Ppkg\UnsupportedApi;

/// Where packages are, asked of ppkg.
///
/// `getInstallPath` is the single most consequential member of the whole shim:
/// a plugin that writes its generated file relative to a WRONG path produces a
/// tree that looks finished and is not. So it is not computed here from
/// `vendor-dir . '/' . $name` — that guess is wrong for every package placed by
/// `extra.installer-paths` — it is asked of ppkg, which placed the tree.
class InstallationManager
{
    public function getInstallPath(PackageInterface $package): ?string
    {
        $r = Bridge::get()->call('install.pathOf', ['package' => $package->getName()]);
        return \is_string($r) ? $r : null;
    }

    public function isPackageInstalled($repo, PackageInterface $package): bool
    {
        return (bool) Bridge::get()->call('install.isInstalled', ['package' => $package->getName()]);
    }

    public function addInstaller(InstallerInterface $installer): void
    {
        // A plugin registering its own installer is `composer/installers` and
        // its kind: it wants to DECIDE where packages go. ppkg places the tree
        // before plugins run, so accepting this would be accepting a decision
        // that can no longer be applied.
        throw new UnsupportedApi(
            'Composer\\Installer\\InstallationManager::addInstaller()',
            'ppkg places the tree before plugins run, so an installer registered here could not move anything. The data form of this, extra.installer-paths, is implemented natively in ppkg.'
        );
    }

    public function removeInstaller(InstallerInterface $installer): void
    {
        throw new UnsupportedApi('Composer\\Installer\\InstallationManager::removeInstaller()');
    }

    public function getInstaller(string $type): InstallerInterface
    {
        throw new UnsupportedApi(
            'Composer\\Installer\\InstallationManager::getInstaller()',
            'ppkg has no installer objects; placement is decided in Zig before plugins run.'
        );
    }
}
