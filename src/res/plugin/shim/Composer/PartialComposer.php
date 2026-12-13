<?php

declare(strict_types=1);

namespace Composer;

use Composer\EventDispatcher\EventDispatcher;
use Composer\Installer\InstallationManager;
use Composer\Package\RootPackageInterface;
use Composer\Repository\RepositoryManager;
use Ppkg\UnsupportedApi;

/// Composer's base for the cut-down object it builds before a full install.
///
/// ## Why the state lives HERE and not on `Composer`
///
/// Because that is where composer 2.11.2 declares it. `getPackage`,
/// `getConfig`, `getInstallationManager`, `getRepositoryManager` and
/// `getEventDispatcher` are all `PartialComposer` methods, inherited by
/// `Composer`; only the locker, the download/archive managers, the plugin
/// manager and the autoload generator belong to `Composer` itself.
///
/// This mattered more than it looks. `preflight.php` resolves a member against
/// composer's real API and reports the class that DECLARES it, and `judge`
/// matches that name against the manifest exactly. With these five declared on
/// `Composer`, every plugin that called `$composer->getPackage()` — which is
/// very nearly all of them — was refused for needing
/// `Composer\PartialComposer::getPackage`, a method the shim did have and had
/// put in the wrong class. The shim was complete and no plugin could run.
class PartialComposer
{
    public function __construct(
        private RootPackageInterface $package,
        private Config $config,
        private InstallationManager $installationManager,
        private RepositoryManager $repositoryManager,
        private EventDispatcher $eventDispatcher
    ) {
    }

    public function setPackage(RootPackageInterface $package): void
    {
        $this->package = $package;
    }

    public function getPackage(): RootPackageInterface
    {
        return $this->package;
    }

    public function setConfig(Config $config): void
    {
        $this->config = $config;
    }

    public function getConfig(): Config
    {
        return $this->config;
    }

    public function setInstallationManager(InstallationManager $manager): void
    {
        $this->installationManager = $manager;
    }

    public function getInstallationManager(): InstallationManager
    {
        return $this->installationManager;
    }

    public function setRepositoryManager(RepositoryManager $manager): void
    {
        $this->repositoryManager = $manager;
    }

    public function getRepositoryManager(): RepositoryManager
    {
        return $this->repositoryManager;
    }

    public function setEventDispatcher(EventDispatcher $dispatcher): void
    {
        $this->eventDispatcher = $dispatcher;
    }

    public function getEventDispatcher(): EventDispatcher
    {
        return $this->eventDispatcher;
    }

    /// `--global`: composer's own home, operated on instead of a project.
    ///
    /// Always false. ppkg has no global install mode, so a plugin branching on
    /// this takes the project branch, which is the only one that could be true
    /// here. Answering rather than throwing is deliberate — the alternative
    /// refuses every plugin that merely asks.
    public function isGlobal(): bool
    {
        return false;
    }

    public function setGlobal(): void
    {
        throw new UnsupportedApi(
            'Composer\\PartialComposer::setGlobal()',
            'ppkg has no global install mode, so there is nothing for this to switch to.'
        );
    }

    /// Untyped on purpose: the hint would be `Composer\Util\Loop`, a class the
    /// shim does not declare, and a type hint that cannot resolve turns a
    /// named refusal into a fatal error at call time.
    public function setLoop($loop): void
    {
        throw new UnsupportedApi(
            'Composer\\PartialComposer::setLoop()',
            'ppkg has no composer Loop: concurrency is Zig\'s (fetch.zig), and the tree is already placed before plugins run.'
        );
    }

    public function getLoop()
    {
        throw new UnsupportedApi(
            'Composer\\PartialComposer::getLoop()',
            'ppkg has no composer Loop: concurrency is Zig\'s (fetch.zig), and the tree is already placed before plugins run.'
        );
    }
}
